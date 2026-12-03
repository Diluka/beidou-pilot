-- @tick.gear 3
-- @tick.budget_ms 250
-- @tick.overrun skip
--
-- 新执行模型的 movement 执行体会话（P2 dev 入口）。只写 move 槽：
-- 从 context.shared 读取调度会话下发的任务/控制事实，执行同图 A→B，
-- 通过共享事实和事件汇报状态/终态；不直接调用调度会话或其他执行体。
local protocol = require("lib.agent.protocol")
local executor = require("lib.movement.executor")
local world_module = require("lib.world")

local function env_of(context)
    return {
        now = tonumber(context.tick and context.tick.time) or 0,
        script_id = context.tick and context.tick.script_id,
        player = context.game.player,
        observe = function() return world_module.observe(context) end,
        scene = function() return context.scene end,
        read = function(topic) return context.shared.read(topic) end,
        publish = function(topic, value, ttl_ms)
            if not protocol.flat(value) then return false, "invalid_value" end
            return context.shared.publish(topic, value, ttl_ms, "role")
        end,
        event = function(topic, value, options)
            if not protocol.flat(value) then return false, "invalid_value" end
            return context.events.publish(topic, value, options)
        end,
    }
end

function main(context)
    if type(context.shared) ~= "table" or type(context.events) ~= "table" or type(context.game) ~= "table" then
        context.state.movement_unavailable = "shared_events_or_game_unavailable"
        return "done"
    end
    local state = context.state
    state.movement = state.movement or {avoid = {}}
    local env = env_of(context)
    local ok, reason = executor.step(state.movement, env)
    if not ok then
        context.state.movement_error = tostring(reason)
        context.events.publish("agent.error", {scope = "movement", reason = tostring(reason)}, {
            level = "urgent",
            ttl_ms = 2000,
        })
        return "done"
    end
    return true
end
