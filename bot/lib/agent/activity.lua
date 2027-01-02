-- 主控心跳和换装共用本拍目标与执行体已提交的短期反馈，不推进任务，也不读取历史报告。
local protocol = require("lib.agent.protocol")
local hunt_order = require("lib.agent.hunt_order")
local M = {}

local function owned(ctx, role, topic)
    local entry = ctx.state.agent_manager.sessions[role]
    local fact = entry and entry.session_id and not entry.stopping and ctx.shared.read(topic)
    if fact and fact.session_id == entry.session_id then return fact.value end
end

local function combat(ctx, world, request, kind)
    if request.map_id ~= world.map_id or kind == "hunt" and request.scene_generation ~= world.scene_generation then
        return {kind = kind, phase = "paused"}
    end
    local goal = owned(ctx, "agent:scheduler", "agent.goal.status")
    if not goal or goal.request_id ~= request.request_id or goal.state ~= "active" then
        return {kind = kind, phase = "starting"}
    end
    local activity = {kind = kind, phase = kind == "move" and "travel" or "active"}
    local task = owned(ctx, "agent:scheduler", protocol.task_topic("combat"))
    if not task or task.goal_id ~= goal.goal_id or task.request_id ~= request.request_id
        or task.version ~= protocol.VERSION or task.map_id ~= world.map_id then return activity end
    local feedback = owned(ctx, "agent:combat", protocol.state_topic("combat"))
    if kind == "hunt" then
        local order = owned(ctx, "agent:scheduler", hunt_order.TOPIC)
        if not order or not order.version or order.version < 1
            or order.request_id ~= request.request_id or order.goal_id ~= goal.goal_id
            or order.combat_id ~= task.task_id or order.map_id ~= world.map_id
            or order.scene_generation ~= world.scene_generation then return activity end
        if order.phase == "paused" or order.phase == "wait" then return {kind = kind, phase = order.phase} end
        if order.phase == "travel" or order.phase == "scout" then activity.phase = "travel" end
        local coord = ctx.state.agent_manager.coord
        if not feedback or feedback.hunt_version ~= order.version or feedback.scope_seq ~= order.scope_seq
            or order.scope_seq ~= (coord and coord.live and coord.scope_seq) then return activity end
    end
    -- 站位、转向等反馈也带对象号，但不是接战；接战仍不等于命中或击杀。
    if feedback and feedback.request_id == request.request_id and feedback.goal_id == goal.goal_id
        and feedback.task_id == task.task_id and feedback.scene_generation == world.scene_generation
        and (feedback.phase == "engaged" or feedback.phase == "jump_throw" and feedback.reason == "attacking")
        and feedback.target_id > 0 then
        activity.phase, activity.target_id = "fight", feedback.target_id
        activity.combat_session_id = ctx.state.agent_manager.sessions["agent:combat"].session_id
    end
    return activity
end

function M.snapshot(ctx, world, paused)
    local state = ctx.state.agent_manager
    local worker, request = state.maintenance, state.active_request
    local job = worker and worker.job
    if state.condition.dead then return {kind = "dead", phase = "wait"} end
    if state.rewards.window_blocked or state.recovery then return {kind = "busy", phase = "blocked"} end
    if job and job.interrupt then return {kind = "maintenance", phase = "paused"} end
    if state.pending_command then return {kind = "busy", phase = "wait"} end
    if state.kpq then return {kind = "kpq", phase = state.kpq.session.session_id and "active" or "starting"} end
    if state.lpq then return {kind = "lpq", phase = state.lpq.session.session_id and "active" or "starting"} end
    if job and job.kind == "move" then return {kind = "move", phase = "travel"} end
    if job and job.kind == "follow_travel" then return {kind = "follow", phase = "travel"} end
    if paused or job or state.profession.refuge or worker and (worker.handoff or worker.feeding) then
        return {kind = "maintenance", phase = "active"}
    end
    if state.suspended and not request then return {kind = state.suspended.request.kind, phase = "paused"} end
    if not request then
        local quest = state.pool.goals.party_quest
        if quest then return {kind = quest.kind, phase = "starting"} end
        -- 待命避险由调度器发起，没有外部请求号。停止时 epoch 会改变。
        local move = owned(ctx, "agent:scheduler", protocol.task_topic("movement"))
        if move and move.request_kind == "idle" and move.epoch == (state.idle_epoch or ctx.tick.script_id)
            and move.scene_generation == world.scene_generation then return {kind = "move", phase = "travel"} end
        return {kind = "idle", phase = "idle"}
    end
    if request.kind == "follow" then
        local leg, report = state.follow.leg, state.follow_report
        -- 玩家暂时不可见时保留原路段，但执行体已停止追旧坐标。
        if not leg or report.request_id == request.request_id and report.phase == "waiting_observation" then
            return {kind = "follow", phase = "wait"}
        end
        return {kind = "follow", phase = leg.kind == "navigate" and "travel" or "active"}
    end
    if request.kind == "navigate" then
        if request.avoid_damage == 1 then return combat(ctx, world, request, "move") end
        return {kind = "move", phase = "travel"}
    end
    if request.kind == "hunt" or request.kind == "combat" then return combat(ctx, world, request, request.kind) end
    return {kind = "busy", phase = "active"}
end

return M
