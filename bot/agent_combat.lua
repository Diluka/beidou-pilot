-- @tick.gear 3
-- @tick.budget_instructions 10000000
-- @tick.overrun skip

-- 战斗执行体只写 skill 槽；目标区域/模式/目标来自
-- directive，Goal 只表示一场战斗会话；不移动、不用物品。状态/终态通过共享事实和事件汇报。
local protocol = require("lib.agent.protocol")
local combat_executor = require("lib.combat.executor")
local environment = require("lib.combat.environment")
local io_module = require("lib.io")

local function env_of(context, now)
    return environment(context, now, {
        script_id = context.tick and context.tick.script_id,
        controller = context.state.controller,
        dialog_open = not protocol.dialog_closed(context.game.dialog),
        scheduler = context.state.scheduler,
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
    })
end

function main(context)
    if context.state.air_sample then require("lib.combat.air_sample").observe(context) end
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
