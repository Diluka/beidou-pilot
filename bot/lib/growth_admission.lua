-- The default Bot owns grants, not growth decisions. Each brief window names
-- one worker; its old inputs must drain before the main behavior resumes.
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
    local fact = ctx.shared.read("bot.primary_goal")
    local goal = fact and fact.session_id == "resident-primary-goal" and fact.value
    local scope = workflow and goal and goal.kind == "supply" and goal.request_id == workflow.token
        and not goal.workflow_token and workflow.equipment_ref
    local safe = not preempt and goal and goal.controller_session_id == tick.script_id
        and (scope or not workflow and not state.supply_retreat
            and (goal.kind == "idle" or goal.kind == "hunt" or goal.kind == "follow"))
        and world.ready and world.character and world.character.id == goal.character_id
        and world.character.hp and world.character.hp > 0
        and not state.bot.supply_requested and not state.bot.supply_inflight
        and not state.revive_pending and not state.primary_idle_request and not state.primary_move_handoff
        and not state.primary_idle_release and not state.quick_move and not state.binding_nav and not state.travel
    local claim = lane.claim
    if claim then
        local observed = ctx.shared.read("bot.growth." .. claim.worker)
        local report = observed and observed.session_id == claim.session_id and observed.value
        local worker = tick.session_status(claim.session_id)
        local ready = safe and goal.status == "ready" and goal.growth_window == claim.window
            and goal.executor_session_id == tick.script_id and goal.scene_generation == scene
        if not safe or not worker or worker.status ~= "running" or not state.bot.config
            or state.bot.config[enabled[claim.worker]] == 0 or claim.scene_generation ~= scene or now >= lane.deadline
            or claim.equipment_ref ~= (scope or nil)
            or goal.status == "transaction_unknown" or claim.generation and (not ready or goal.generation ~= claim.generation)
            or report and report.window == claim.window and not report.blocking then
            if not lane.revoked then lane.revoked = true; ctx.shared.publish("bot.growth_admission", false, 500, "role"); return true end
        end
        if lane.revoked then
            ctx.shared.publish("bot.growth_admission", false, 500, "role")
            if not claim.generation or worker and worker.control_released == true then
                lane.claim, lane.revoked, lane.next_at = nil, nil, now + 1
                return false
            end
        elseif ready then
            if claim.generation then ctx.shared.publish("bot.growth_admission", claim, 500, "role")
            else
                local status = ctx.game.player.status()
                if status and #status.held == 0 and status.slots.transaction.input_action == nil
                    and not tick.control_release_pending and report and report.demand == true
                    and report.character_id == goal.character_id and report.scene_generation == scene then
                    claim.generation = goal.generation
                    if scope then lane.last_equipment_token = workflow.token end
                    lane.deadline = now + (claim.worker == "equipment" and 6 or 2.5)
                    ctx.shared.publish("bot.growth_admission", claim, 500, "role")
                end
            end
        end
        return true
    end
    if not safe or goal.status ~= "ready" or goal.growth_window or now < lane.next_at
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
            and report.character_id == goal.character_id and report.scene_generation == scene then
            lane.sequence = lane.sequence + 1
            lane.claim = {worker = name, session_id = id, window = tick.script_id .. ":" .. lane.sequence,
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
function M.retire_for_supply(ctx)
    if not ctx.growth_sessions then return true end
    local bindings = {}
    local drained = true
    for worker, id in pairs(ctx.growth_sessions) do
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
