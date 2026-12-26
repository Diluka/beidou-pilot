-- @tick.gear 3
-- @tick.budget_ms 250
-- @tick.overrun skip
-- 手动 script start 绝对路径时，确保能按包根 require lib.*。
local function ensure_package_path()
    local source = debug.getinfo(1, "S").source
    local root = type(source) == "string" and source:match("^@(.-)/[^/]+$") or nil
    if root and root ~= "" and not package.path:find(root .. "/?.lua;", 1, true) then
        package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path
    end
end
ensure_package_path()

--
-- 新执行模型的 movement 执行体会话（P2 dev 入口）。只写 move 槽：
-- 从 context.shared 读取调度会话下发的任务/控制事实，执行同图 A→B，
-- 通过共享事实和事件汇报状态/终态；不直接调用调度会话或其他执行体。
local protocol = require("lib.agent.protocol")
local executor = require("lib.movement.executor")
local world_module = require("lib.world")
local hunt_range = require("lib.hunt_range")
local io_module = require("lib.io")

local function env_of(context, now)
    return {
        now = now,
        real_now = context.tick.time,
        character = context.game.character,
        script_id = context.tick and context.tick.script_id,
        controller = context.state.controller,
        scheduler = context.state.scheduler,
        player = context.game.player,
        dialog_open = context.game.dialog and context.game.dialog.dialog_open,
        aim = hunt_range.aim,
        attack_terrain = function() return context.game.attack_terrain end,
        facing = function()
            local facing = context.game.world.facing
            return facing and facing:lower()
        end,
        velocity = function()
            local physics = context.game.character and context.game.character.physics
            return physics and physics.velocity and physics.velocity.x
        end,
        await_vertical = function()
            return not context.tick or not context.tick.await_slot or context.tick.await_slot("move_y")
        end,
        movement = function()
            local character = context.game.character
            return character and character.movement or nil
        end,
        observe = function() return world_module.observe(context) end,
        players = function()
            local scene = context.game.scene
            return scene and scene.players
        end,
        scene = function() return context.scene end,
        read = function(topic) return context.shared.read(topic) end,
        publish = function(topic, value, ttl_ms)
            if not protocol.flat(value) then return false, "invalid_value" end
            return context.shared.publish(topic, value, ttl_ms, "role")
        end,
        event = function(topic, value, options)
            if not protocol.flat(value) then return false, "invalid_value" end
            local ok, seq = context.events.publish(topic, value, options)
            if ok then io_module.event(context, "agent/" .. topic:gsub("%.", "/"), value) end
            return ok, seq
        end,
    }
end

function main(context)
    if type(context.shared) ~= "table" or type(context.events) ~= "table" or type(context.game) ~= "table" then
        context.state.movement_unavailable = "shared_events_or_game_unavailable"
        return "done"
    end
    local now = protocol.active_time(context)
    if not now then
        context.game.player.stop("owned")
        return true, context.state.result
    end
    local state = context.state
    state.movement = state.movement or {avoid = {}}
    local env = env_of(context, now)
    local ok, reason = executor.step(state.movement, env)
    local movement = state.movement
    if movement.task_id and now - (state.agent_movement_audit_at or -1) >= 1 then
        state.agent_movement_audit_at = now
        io_module.event(context, "agent/movement_state", {
            task_id = movement.task_id,
            phase = movement.phase,
            x = movement.x,
            y = movement.y,
            platform = movement.platform,
            attempts = movement.attempts,
            replans = movement.replans,
        })
    end
    if not ok then
        context.state.movement_error = tostring(reason)
        context.events.publish("agent.error", {scope = "movement", reason = tostring(reason)}, {
            level = "urgent",
            ttl_ms = 2000,
        })
        return "done"
    end
    return true, protocol.receipt(state, env)
end
