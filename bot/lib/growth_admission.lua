-- The default Bot owns grants, not growth decisions. Each brief window names
-- one worker; its old inputs must drain before the main behavior resumes.
local M = {}
local workers = {"equipment", "ap", "sp"}
local enabled = {equipment = "resident_equipment_enabled", ap = "resident_ap_enabled", sp = "resident_sp_enabled"}

function M.step(ctx, world)
    local sessions = ctx.growth_sessions
    if not sessions then return false end
    local state, player = ctx.state, ctx.game.player
    local now = ctx.tick.time
    local lane = state.growth_lane
    if not lane then
        lane = {cursor = 0, sequence = 0, next_at = now + 1}
        state.growth_lane = lane
    end
    local fact = ctx.shared.read("bot.primary_goal")
    local goal = fact and fact.session_id == "resident-primary-goal" and fact.value
    local safe = goal and goal.status == "ready" and goal.executor_session_id == ctx.tick.script_id
        and (goal.kind == "idle" or goal.kind == "hunt" or goal.kind == "follow" or goal.kind == "navigate")
        and world.ready and world.character and world.character.id == goal.character_id
        and world.character.hp and world.character.hp > 0
        and not state.supply_retreat and not state.bot.supply_requested and not state.bot.supply_inflight
        and not state.revive_pending and not state.primary_idle_request and not state.primary_move_handoff
        and not state.primary_idle_release and not state.quick_move
    local status = player.status()
    local grant = lane.grant
    if grant then
        local observed = ctx.shared.read("bot.growth." .. grant.worker)
        local report = observed and observed.session_id == grant.session_id and observed.value
        local worker = ctx.tick.session_status(grant.session_id)
        if lane.revoked or not safe or grant.generation ~= goal.generation
            or grant.scene_generation ~= ctx.tick.scene_generation or now >= lane.deadline
            or not worker or worker.status ~= "running"
            or report and report.window == grant.window and not report.blocking then
            lane.revoked = true
            -- Stop renewing first. An explicit deny overrides the cached grant
            -- before another action callback can see it as permission.
            ctx.shared.publish("bot.growth_admission", false, 500, "role")
            if not lane.revoked_at then lane.revoked_at = now; return true end
            if worker and worker.control_released then
                lane.grant, lane.revoked, lane.revoked_at = nil, nil, nil
                lane.next_at = now + 1
                return false
            end
            return true
        end
        ctx.shared.publish("bot.growth_admission", grant, 500, "role")
        return true
    end
    if not safe or now < lane.next_at or #status.held ~= 0
        or status.slots.transaction.input_action ~= nil or ctx.tick.control_release_pending then return false end
    for _ = 1, #workers do
        lane.cursor = lane.cursor % #workers + 1
        local name = workers[lane.cursor]
        local id = sessions[name]
        local worker = id and ctx.tick.session_status(id)
        local observed = ctx.shared.read("bot.growth." .. name)
        local report = observed and observed.session_id == id and observed.value
        if state.bot.config[enabled[name]] ~= 0 and worker and worker.status == "running"
            and report and report.demand == true and report.character_id == goal.character_id
            and report.scene_generation == ctx.tick.scene_generation then
            lane.sequence = lane.sequence + 1
            lane.grant = {worker = name, session_id = id, window = ctx.tick.script_id .. ":" .. lane.sequence,
                generation = goal.generation, scene_generation = ctx.tick.scene_generation}
            lane.deadline = now + (name == "equipment" and 6 or 2.5)
            ctx.shared.publish("bot.growth_admission", lane.grant, 500, "role")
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
