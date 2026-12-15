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
-- combat 执行体会话（#816 契约入口）：只写 skill 槽；目标区域/模式/目标来自
-- directive，Goal 只表示一场战斗会话；不移动、不用物品。状态/终态通过共享事实和事件汇报。
local protocol = require("lib.agent.protocol")
local config = require("lib.config")
local combat_executor = require("lib.combat.executor")
local world_module = require("lib.world")
local hunt_range = require("lib.hunt_range")
local skills = require("lib.combat.skills")
local io_module = require("lib.io")

local function env_of(context, now)
    return {
        context = context,
        bot_root = config.root(context),
        now = now,
        real_now = context.tick.time,
        character = context.game.character,
        script_id = context.tick and context.tick.script_id,
        controller = context.state.controller,
        scheduler = context.state.scheduler,
        player = context.game.player,
        navigation = function()
            local terrain = context.scene and context.scene.terrain
            return terrain and terrain.navigation
        end,
        observe = function() return world_module.observe(context) end,
        facing = function()
            local facing = context.game.world and context.game.world.facing
            return type(facing) == "string" and facing:lower() or nil
        end,
        attack_terrain = function() return context.game.attack_terrain end,
        resolve = skills.choose,
        aim = hunt_range.aim,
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
        context.state.combat_unavailable = "shared_events_or_game_unavailable"
        return "done"
    end
    local now = protocol.active_time(context)
    if not now then
        if context.state.combat then combat_executor.reset_encounter(context.state.combat) end
        context.game.player.stop("owned")
        return true, context.state.result
    end
    local state = context.state
    state.combat = state.combat or {}
    local env = env_of(context, now)
    local ok, reason = combat_executor.step(state.combat, env)
    if not ok then
        context.state.combat_error = tostring(reason)
        context.events.publish("agent.error", {scope = "combat", reason = tostring(reason)}, {
            level = "urgent",
            ttl_ms = 2000,
        })
        return "done"
    end
    return true, protocol.receipt(state, env)
end
