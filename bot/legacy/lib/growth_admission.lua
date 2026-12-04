-- The default Bot owns grants, not growth decisions. Each brief window names
-- one worker; its old inputs must drain before the main behavior resumes.
-- T4.3 R2：窗口依据读取主控直接发布的 bot.controller_context；窗口串本身唯一，
-- 不再依赖 coordinator goal 代际。supply equip 交接同样消费 controller_context
-- 直接投影的窗口 token 与状态。
local M = {}
local workers = {"equipment", "ap", "sp"}
local enabled = {equipment = "resident_equipment_enabled", ap = "resident_ap_enabled", sp = "resident_sp_enabled"}

function M.step(ctx, world, preempt, workflow)
    local sessions = ctx.growth_sessions
    if not sessions then return false end
    local state, tick = ctx.state, ctx.tick
    local now, scene = tick.time, tick.scene_generation
    local lane = state.growth_lane
    if not lane then
        lane = {cursor = 0, sequence = 0, next_at = now + 1}
        state.growth_lane = lane
    end
    local control_fact = ctx.shared.read("bot.controller_context")
    local control = control_fact and control_fact.value
    -- supply 收货许可由主控在 controller_context 直接投影：协调者正在执行 ready 的
    -- supply workflow 且其窗口 token 与本窗口一致时才打开装备窗口，不再中转 goal。
    local scope = workflow and type(control) == "table" and control.kind == "supply"
        and control.status == "ready" and control.growth_supply_token == workflow.token
        and workflow.equipment_ref
    -- R2：主控把会阻断成长窗口的业务状态汇总成 growth_blocked 事实；本会话只做
    -- 窗口选择。旧 state 字段检查保留给主控内联调用方/测试（驱动会话 state 为空）。
    local safe = not preempt and not ctx.growth_blocked and control
        and type(control.controller_session_id) == "string"
        and (scope or not workflow and not state.supply_retreat
            and control.phase == nil
            and (control.kind == "idle" or control.kind == "hunt" or control.kind == "follow"))
        and world.ready and world.character and world.character.id == control.character_id
        and world.character.hp and world.character.hp > 0
        and not state.bot.supply_requested and not state.bot.supply_inflight
        and not state.revive_pending and not state.primary_idle_request
        and not state.primary_idle_release and not state.quick_move and not state.binding_nav and not state.travel
    local claim = lane.claim
    if claim then
        local observed = ctx.shared.read("bot.growth." .. claim.worker)
        local report = observed and observed.session_id == claim.session_id and observed.value
        local worker = tick.session_status(claim.session_id)
        local ready = safe and control.status == "ready" and control.growth_window == claim.window
            and control.scene_generation == scene
        if not safe or not worker or worker.status ~= "running" or not state.bot.config
            or state.bot.config[enabled[claim.worker]] == 0 or claim.scene_generation ~= scene or now >= lane.deadline
            or claim.equipment_ref ~= (scope or nil)
            or control.status ~= "ready" or claim.granted and not ready
            or report and report.window == claim.window and not report.blocking then
            if not lane.revoked then lane.revoked = true; ctx.shared.publish("bot.growth_admission", false, 500, "role"); return true end
        end
        if lane.revoked then
            ctx.shared.publish("bot.growth_admission", false, 500, "role")
            if not claim.granted or worker and worker.control_released == true then
                lane.claim, lane.revoked, lane.next_at = nil, nil, now + 1
                return false
            end
        elseif ready then
            if claim.granted then ctx.shared.publish("bot.growth_admission", claim, 500, "role")
            else
                local status = ctx.game.player.status()
                if status and #status.held == 0 and status.slots.transaction.input_action == nil
                    and not tick.control_release_pending and report and report.demand == true
                    and report.character_id == control.character_id and report.scene_generation == scene then
                    claim.granted = true
                    if scope then lane.last_equipment_token = workflow.token end
                    lane.deadline = now + (claim.worker == "equipment" and 6 or 2.5)
                    ctx.shared.publish("bot.growth_admission", claim, 500, "role")
                end
            end
        end
        return true
    end
    if not safe or control.status ~= "ready" or control.growth_window or now < lane.next_at
        or scope and lane.last_equipment_token == workflow.token then return false end
    for _ = 1, #workers do
        lane.cursor = lane.cursor % #workers + 1
        local name = workers[lane.cursor]
        local id = sessions[name]
        local worker = id and tick.session_status(id)
        local observed = ctx.shared.read("bot.growth." .. name)
        local report = observed and observed.session_id == id and observed.value
        if (not scope or name == "equipment") and state.bot.config[enabled[name]] ~= 0
            and worker and worker.status == "running" and report and report.demand == true
            and report.character_id == control.character_id and report.scene_generation == scene then
            lane.sequence = lane.sequence + 1
            lane.claim = {worker = name, session_id = id,
                controller_session_id = control.controller_session_id,
                window = control.controller_session_id .. ":" .. lane.sequence,
                scene_generation = scene, equipment_ref = scope or nil,
                workflow_token = scope and workflow.token or nil, workflow_deadline = scope and workflow.expires_at or nil}
            lane.deadline = now + 2.5
            return true
        end
    end
    return false
end

-- Preserve the old supply supervisor's exact all-release admission until the
-- later local handoff migration; only the bound workers receive this request.
-- R5：主控从 bot.sessions 事实解析会话集合后显式传入；插件会话仍可用自身上下文。
function M.retire_for_supply(ctx, growth_sessions)
    growth_sessions = growth_sessions or ctx.growth_sessions
    if not growth_sessions then return true end
    local bindings = {}
    local drained = true
    for worker, id in pairs(growth_sessions) do
        local status = ctx.tick.session_status(id)
        if not status or status.status == "running" or not status.control_released then
            bindings[worker] = id
            drained = false
        end
    end
    if not drained then ctx.shared.publish("bot.growth_retire", bindings, 500, "role") end
    return drained
end

return M
