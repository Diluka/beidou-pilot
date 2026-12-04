-- T4.3 R1e：follow 会话按主控发布的 controller_state（target/busy）与命令事实自主
-- 激活，不再等待 bot.primary_goal 委派。npc:/portal:/point: 这类 selector 目标
-- 仍由主控直接导航，本会话只负责玩家跟随；目标变化时先撤销旧租约再以新目标
-- 重新激活，避免沿用旧的 mover/跨图阶段。
local resident = require("legacy.lib.field_resident")
local gate = require("legacy.lib.behavior_session")
local follow = require("legacy.lib.follow_phase")
local crossmap = require("legacy.lib.follow_crossmap")
local portal = require("legacy.lib.behavior_portal")
local target_module = require("lib.target")
local M = {}

local hooks = {
    leave = function(context, phase)
        context.state.follow_handoff = crossmap.pause(phase)
    end,
    before_terrain = function(frame, world, memory)
        local handoff = memory.follow_handoff
        if handoff then
            if not crossmap.resume(frame.state, handoff, world, frame.tick.time) then return true end
            memory.follow_handoff = nil
        end
        local handled = crossmap.step(frame, world)
        local phase = frame.state
        portal.record(frame, memory, phase.follow_crossmap and phase.follow_crossmap.travel,
            phase.controller, phase.request_id)
        return handled
    end,
}

local function follow_target(context)
    if type(context) ~= "table" or type(context.shared) ~= "table" then return nil end
    local fact = context.shared.read("bot.controller_state")
    local controller = fact and fact.value
    local target = type(controller) == "table" and controller.target
    if type(target) ~= "string" or target == "" then return nil end
    -- selector 目标（npc:/portal:/point:）由主控直接执行一次性导航。
    if target_module.selector(target) then return nil end
    return target
end

function M.main(context)
    local target = follow_target(context)
    local state = context.state
    -- 目标切换：本 tick 以 enabled=false 撤销旧租约、放键并丢弃阶段，下一 tick
    -- 用新目标重新激活（epoch 递增，换新 request_id）。
    local switched = state.follow_target ~= nil and state.follow_target ~= target
    state.follow_target = target
    local enabled = target ~= nil and not switched and gate.autonomous_enabled(context, "follow")
    local active, status = resident.autonomous_main(context, "follow", follow.step, hooks, enabled,
        {target = target})
    return active, portal.reason(context, status)
end

return M
