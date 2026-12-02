-- Gate only: callers own the behavior and must discard its stage on revoke.
-- Contract: one state per resident session, fresh stage per generation. The
-- coordinator must publish scene_generation and bind the executor before ready. The
-- caller supplies the currently observed scene_generation, never a remembered scene.
-- step(context, state, kind, scene_generation, run, exit) invokes run(goal) only while
-- authorized; exit() disposes the stage and must not send actions. A revoked
-- generation cannot be resumed, including after a transient missing fact.
-- T4.2b: after the shared-fact authorization, a session with lib.behavior_arbiter
-- enabled must also hold the controller's normal lease (decision.grant) for its
-- current request_id; until then it reports true, "waiting" and submits no actions.
local behavior_arbiter = require("lib.behavior_arbiter")
local M = {}
local kinds = {hunt = true, follow = true, navigate = true, idle = true}

function M.step(context, state, kind, scene_generation, run, exit)
    assert(kinds[kind], "invalid behavior kind")
    local fact = context.shared.read("bot.primary_goal")
    local goal = fact and fact.session_id == "resident-primary-goal" and fact.value
    local generation = type(goal) == "table" and goal.generation
    local valid = goal and type(generation) == "number" and generation >= 0
        and generation % 1 == 0 and goal.status == "ready" and goal.kind == kind
        and context.tick.script_id ~= nil and goal.executor_session_id == context.tick.script_id
        and context.game.character and context.game.character.id ~= nil
        and goal.character_id == context.game.character.id
        and scene_generation ~= nil and goal.scene_generation == scene_generation

    if state.active and (not valid or generation ~= state.active) then
        local old = state.active
        state.active = nil
        state.retired = old
        local stopped = context.game.player.stop("owned")
        if stopped == false then state.release_failed = true end
        state.release_pending = true
        exit()
        return false, "revoked"
    end
    if state.release_failed then return false, "release_failed" end
    if state.release_pending then
        local status = context.tick.session_status(context.tick.script_id)
        if not status or status.control_released ~= true then return false, "waiting_release" end
        state.release_pending = nil
    end
    if not valid then return false, "unauthorized" end
    if state.retired and generation <= state.retired then return false, "retired" end
    local arbiter = context.state and context.state.behavior_arbiter
    if type(arbiter) == "table" and arbiter.enabled then
        local request_id = behavior_arbiter.request_id(kind, generation, context.tick.script_id, arbiter.epoch or 0)
        if arbiter.request_id ~= request_id then
            arbiter.request_id = request_id
            arbiter.granted = false
        end
        arbiter.want = true
        arbiter.want_generation = generation
        state.active = generation
        if not arbiter.granted then return true, "waiting" end
        return true, run(goal)
    end
    state.active = generation
    return true, run(goal)
end

return M
