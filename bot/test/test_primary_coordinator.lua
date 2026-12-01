local coordinator = require("primary_coordinator").main
local executor = string.rep("a", 32)
local function fixture(previous)
    local execution, observed, pending, published
    local context = {
        state = {},
        previous_observation = previous,
        game = {character = {id = 7}},
        tick = {session_status = function(id)
            assert(id == executor)
            return execution
        end},
        shared = {
            read = function(topic)
                assert(topic == "bot.primary_executor")
                return observed and {session_id = executor, value = observed}
            end,
            publish = function(topic, value, ttl, scope)
                assert(topic == "bot.primary_goal" and ttl > 0 and scope == "role")
                published = value
                return true
            end,
        },
    }
    return function(report, status, release_pending)
        observed, execution, pending = report, status, release_pending
        context.tick.control_release_pending = pending == true
        coordinator(context)
        return published
    end
end

local fresh = fixture()
assert(fresh(nil, nil, true).status == "waiting_release")
assert(fresh().kind == "idle" and fresh().status == "ready")
local active = {status = "running", control_released = false}
local released = {status = "running", control_released = true}
for _, terminal in ipairs({"failed", "cancelled", "completed"}) do
    local step = fixture()
    assert(step({kind = "hunt"}, active).kind == "hunt")
    assert(step().status == "waiting_release")
    assert(step(nil, {status = terminal, control_released = false}).status == "waiting_release")
    local finished = step(nil, {status = terminal, control_released = true})
    assert(finished.kind == "idle" and finished.status == "ready" and finished.last_outcome == terminal)
    assert(step().status == "ready")
end
local step = fixture()
assert(step({kind = "navigate", target = "point"}, active).status == "ready")
local requested = {kind = "idle", request_id = "one"}
assert(step(requested, released).status == "waiting_release") -- release before this frame's commit is not evidence
assert(step(requested, active).status == "waiting_release")
local ack = step(requested, released)
assert(ack.status == "ready" and ack.request_id == "one" and ack.executor_session_id == executor)
assert(step({kind = "idle", request_id = "two"}, released).status == "waiting_release")
assert(step({kind = "idle", request_id = "two", status = "transaction_unknown"}, released).status == "transaction_unknown")
local stopped = step(nil, {status = "cancelled", reason = "stopped", control_released = true})
assert(stopped.kind == "idle" and stopped.status == "stopped")
assert(step().status == "stopped")
local restored_stop = fixture({kind = "navigate", target = "point", generation = 8, status = "stopped"})
assert(restored_stop().status == "stopped" and restored_stop().kind == "navigate" and restored_stop().target == "point")
local resume_unknown = fixture({kind = "idle", generation = 9, status = "transaction_unknown",
    executor_session_id = executor, request_id = "pending"})
assert(resume_unknown().status == "transaction_unknown")
local request = {kind = "idle", request_id = "pending"}
assert(resume_unknown(request, released).status == "waiting_release")
assert(resume_unknown(request, active).status == "waiting_release")
assert(resume_unknown(request, released).status == "ready")
local begin_nav = fixture()
local nav = {kind = "navigate", request_id = "move-once"}
assert(begin_nav(nav, released).status == "waiting_release")
assert(begin_nav(nav, active).status == "waiting_release")
assert(begin_nav(nav, released).status == "ready")
local context = {state = {}, tick = {}, game = {}, shared = {
    read = function() end,
    publish = function() return false, "shared_role_unavailable" end,
}}
assert(coordinator(context) == nil)
context.shared.publish = function() return false, "shared_topic_owned" end
local status, reason = coordinator(context)
assert(status == "failed" and reason == "shared_topic_owned")

local worker_id = string.rep("b", 32)
local worker_status, main_status = {status = "running", control_released = true}, released
local report = {kind = "idle", delegate_session_id = worker_id}
local delegated = {state = {}, game = {character = {id = 7}},
    tick = {scene_generation = 4, session_status = function(id)
        assert(id == worker_id or id == executor)
        return id == worker_id and worker_status or main_status
    end},
    shared = {read = function() return report and {session_id = executor, value = report} end,
        publish = function() return true end},
}
local first = coordinator(delegated)
assert(first.status == "waiting_release" and first.executor_session_id == worker_id and first.controller_session_id == executor)
assert(coordinator(delegated).status == "ready")
report = {kind = "hunt"}
worker_status.control_released = false
assert(coordinator(delegated).status == "waiting_release", "old sidecar never releases and transfers in the same callback")
assert(coordinator(delegated).status == "waiting_release", "new controller actions wait while the old sidecar holds input")
worker_status.control_released = true
local ready = coordinator(delegated)
assert(ready.status == "ready" and ready.kind == "hunt" and ready.executor_session_id == executor)
report = {kind = "idle", delegate_session_id = worker_id}
assert(coordinator(delegated).status == "waiting_release")
local idle = coordinator(delegated)
assert(idle.status == "ready" and idle.scene_generation == 4)
delegated.tick.scene_generation = 5
local next_scene = coordinator(delegated)
assert(next_scene.status == "waiting_release" and next_scene.generation > idle.generation)
assert(coordinator(delegated).scene_generation == 5)
worker_status = {status = "cancelled", control_released = false}
assert(coordinator(delegated).status == "waiting_release")
assert(coordinator(delegated).status == "waiting_release", "a cancelled sidecar may still own unreleased input")
worker_status.control_released = true
local fallback = coordinator(delegated)
assert(fallback.kind == "idle" and fallback.status == "ready" and fallback.executor_session_id == executor)
local function portal_case()
    local worker = {status = "running", control_released = true}
    local controller = {status = "running", control_released = true}
    local intent = {kind = "follow", target = "owner", request_id = "r", delegate_session_id = worker_id}
    local c = {state = {}, game = {character = {id = 7}, world = {ready = true, map_id = 100, scene_generation = 4}},
        tick = {time = 10, scene_generation = 4, session_status = function(id)
            return id == worker_id and worker or controller
        end}, shared = {read = function(topic)
            if topic == "bot.primary_executor" then return {session_id = executor, value = intent} end
        end, publish = function(_, value)
            for _, scalar in pairs(value) do assert(type(scalar) ~= "table", "shared facts are flat") end
            return true
        end}}
    coordinator(c)
    assert(coordinator(c).status == "ready")
    worker.accepted_return_reason = {kind = "portal_pending", character_id = 7, controller_session_id = executor,
        request_id = "r", source_map_id = 100, scene_generation = 4, expected_map_id = 200, deadline = 13}
    return c, worker, function(value) intent = value end, controller
end
local p, pw, set_intent = portal_case()
set_intent({kind = "hunt", target = "new"})
pw.status, pw.control_released = "cancelled", false
assert(coordinator(p).status == "waiting_release")
pw.control_released = true
local saved = coordinator(p)
assert(saved.status == "waiting_release", "portal must outlive native release")
p.state, p.previous_observation = {}, saved
assert(coordinator(p).status == "waiting_release", "restart must preserve portal barrier")
p.game.world.map_id, p.game.world.scene_generation, p.tick.scene_generation = 200, 5, 5
assert(coordinator(p).status == "ready", "expected scene confirms portal")
local wrong, _, change_wrong = portal_case()
change_wrong({kind = "hunt"})
assert(coordinator(wrong).status == "waiting_release")
wrong.game.world.map_id, wrong.game.world.scene_generation, wrong.tick.scene_generation = 300, 5, 5
local blocked = coordinator(wrong)
assert(blocked.status == "transaction_unknown" and blocked.last_outcome == "portal_result_unconfirmed")
assert(coordinator(wrong).status == "transaction_unknown", "unknown must not auto-clear")
local expired, _, change_expired = portal_case()
change_expired({kind = "hunt"})
coordinator(expired)
expired.tick.time = 13
assert(coordinator(expired).last_outcome == "portal_result_unconfirmed")
for _, armed_only in ipairs({false,true}) do
    local late, worker, change = portal_case()
    worker.accepted_return_reason.rope_armed_only = armed_only or nil
    change({kind = "hunt"})
    assert(coordinator(late).status == "waiting_release")
    late.game.world.map_id, late.game.world.scene_generation, late.tick.scene_generation = 200,5,5
    late.tick.time = 13
    local settled = coordinator(late)
    if armed_only then
        assert(settled.status == "transaction_unknown" and settled.last_outcome == "portal_result_unconfirmed")
    else
        assert(settled.status == "ready", "existing explicit portal confirmation is unchanged")
    end
end
local final, final_worker, change_final = portal_case()
local early = final_worker.accepted_return_reason
local submitted = {}
for key, value in pairs(early) do submitted[key] = value end
early.rope_armed_only = true
assert(coordinator(final).portal.deadline == 13)
submitted.deadline = 15
final_worker.accepted_return_reason = submitted
final.tick.time = 12
assert(coordinator(final).portal.deadline == 15, "the same leg's explicit Up keeps its original confirmation window")
change_final({kind = "hunt"})
final.game.world.map_id, final.game.world.scene_generation, final.tick.scene_generation = 200,5,5
final.tick.time = 14
assert(coordinator(final).status == "waiting_release" and final.state.portal == nil)
assert(coordinator(final).status == "ready")
local mismatched, mw, change_mismatched = portal_case()
mw.accepted_return_reason.request_id = "earlier-request"
change_mismatched({kind = "hunt"})
assert(coordinator(mismatched).status == "waiting_release")
assert(coordinator(mismatched).status == "ready", "a previous request cannot hold a successor")
local halt, hw, halt_intent, hc = portal_case()
halt_intent({kind = "hunt"})
coordinator(halt)
halt.tick.time = 13
assert(coordinator(halt).status == "transaction_unknown")
hc.status, hc.reason, hc.control_released = "cancelled", "stopped", true
hw.control_released = true
assert(coordinator(halt).status == "stopped", "explicit all-stop clears portal lock")
print("primary coordinator release gate: ok")
