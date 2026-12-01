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
print("primary coordinator release gate: ok")
