-- @tick.budget_ms 250
-- T4.3 R2：成长 admission 调度移出主控，作为插件主机启动的独立会话运行。
-- 本会话只负责“选择哪个 worker 获得下一个窗口”并发布 bot.growth_lane /
-- bot.growth_admission 事实；主控观察 lane 事实决定是否让行，不再调度成长窗口。
local growth_admission = require("legacy.lib.growth_admission")
local world_module = require("lib.world")
local state_module = require("legacy.lib.state")

local function reconcile_state(context)
    local state = context.state
    state.bot_root = state.bot_root or context.bot_root or "/work/bot"
    if not state.bot then
        state_module.bot_root = state.bot_root
        state.bot = {config = state_module.new().config}
    end
    local sessions_fact = context.shared.read("bot.sessions")
    local sessions = sessions_fact and sessions_fact.value
    if type(sessions) == "table" and sessions.managed == "1" then
        context.growth_sessions = {equipment = sessions.equipment, ap = sessions.ap, sp = sessions.sp}
    end
end

local function controller_context(context)
    local fact = context.shared.read("bot.controller_context")
    local value = fact and fact.value
    if type(value) ~= "table" then return nil end
    return value
end

local function workflow_of(control)
    if type(control.growth_workflow_token) ~= "string" then return nil end
    return {
        token = control.growth_workflow_token,
        equipment_ref = control.growth_workflow_equipment_ref,
        expires_at = control.growth_workflow_expires_at,
        scene_generation = control.growth_workflow_scene_generation,
    }
end

local function publish_lane(context, lane)
    local claim = lane and lane.claim
    if not claim then
        context.shared.publish("bot.growth_lane", false, 1000, "role")
        return
    end
    local value = {
        window = claim.window,
        worker = claim.worker,
        session_id = claim.session_id,
        scene_generation = claim.scene_generation,
        controller_session_id = claim.controller_session_id,
        granted = claim.granted and 1 or 0,
    }
    if claim.equipment_ref then value.equipment_ref = claim.equipment_ref end
    if claim.workflow_token then value.workflow_token = claim.workflow_token end
    if claim.workflow_deadline then value.workflow_deadline = claim.workflow_deadline end
    context.shared.publish("bot.growth_lane", value, 1000, "role")
end

function main(context)
    reconcile_state(context)
    if not context.growth_sessions then return true end
    local control = controller_context(context)
    if not control then return true end
    local world = world_module.observe(context)
    context.growth_blocked = control.growth_blocked == 1
    growth_admission.step(context, world, false, workflow_of(control))
    publish_lane(context, context.state.growth_lane)
    return true
end
