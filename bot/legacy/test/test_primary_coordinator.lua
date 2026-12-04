local coordinator = require("legacy.primary_coordinator").main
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
                assert(topic == "bot.controller_context")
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
            if topic == "bot.controller_context" then return {session_id = executor, value = intent} end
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
local workflow, retiring, set_workflow = portal_case()
local other_read, other_status = workflow.shared.read, workflow.tick.session_status
local token = string.rep("a", 32)
local survival = {status = "running", control_released = true}
local request = {session_id = executor, value = {token = token, kind = "quest", request_id = "quest-r",
    character_id = 7, scene_generation = 4, survival = "survival", follow = worker_id, allow_input = true}}
local permit
workflow.tick.control_release_pending = false
workflow.tick.session_status = function(id)
    if id == "survival" then return survival end
    return other_status(id)
end
workflow.shared.read = function(topic)
    if topic == "bot.workflow_yield" then return request end
    return other_read(topic)
end
workflow.shared.publish = function(topic, value, ttl, scope)
    if topic == "bot.workflow_input" then
        assert(ttl == 500 and scope == "scene")
        permit = value
    end
    return true
end
retiring.control_released = false
set_workflow({kind = "quest", request_id = "quest-r"})
assert(not coordinator(workflow).workflow_token)
retiring.control_released = true
assert(not coordinator(workflow).workflow_token, "native release is not proof of portal completion")
assert(permit == nil)
workflow.game.world.map_id, workflow.game.world.scene_generation, workflow.tick.scene_generation = 200, 5, 5
assert(not coordinator(workflow).workflow_token, "workflow must carry the fresh scene")
request.value.scene_generation = 5
request.session_id = worker_id
assert(not coordinator(workflow).workflow_token, "a non-controller cannot request workflow inputs")
request.session_id = executor
survival.control_released = false
assert(not coordinator(workflow).workflow_token, "an active item action delays interaction admission")
survival.control_released = true
assert(coordinator(workflow).workflow_token == token and permit.controller == executor and permit.survival == "survival"
    and permit.follow == worker_id, "an idle but running survival session is allowed")
request.value.allow_input = false
local hold = coordinator(workflow)
assert(not hold.workflow_token and permit == false and hold.workflow_members.survival == "survival",
    "an expired interaction still keeps a locally released hold")
request.value.allow_input = true
assert(coordinator(workflow).workflow_token == token)
request.value.request_id = "old-request"
assert(not coordinator(workflow).workflow_token and permit == false, "revocation overwrites the cached permit")
local growing, old_worker, set_growth = portal_case()
old_worker.control_released = false
set_growth({kind = "follow", target = "owner", request_id = "r", delegate_session_id = worker_id,
    growth_window = "window-1"})
local draining = coordinator(growing)
assert(draining.status == "waiting_release" and draining.kind == "follow" and draining.executor_session_id == executor)
assert(draining.growth_window == "window-1" and draining.retiring_session_id == worker_id)
growing.state, growing.previous_observation = {}, draining
assert(coordinator(growing).status == "waiting_release", "coordinator restart must still wait for exact old worker")
old_worker.control_released = true
assert(coordinator(growing).status == "waiting_release", "release alone cannot confirm a portal before growth")
growing.game.world.map_id, growing.game.world.scene_generation, growing.tick.scene_generation = 200, 5, 5
local allowed = coordinator(growing)
assert(allowed.status == "ready" and allowed.growth_window == "window-1" and allowed.executor_session_id == executor)
set_growth({kind = "follow", target = "owner", request_id = "r", delegate_session_id = worker_id})
assert(coordinator(growing).status == "waiting_release")
local restored = coordinator(growing)
assert(restored.status == "ready" and restored.executor_session_id == worker_id and not restored.growth_window
    and restored.generation > allowed.generation)
-- R1f-2b-2：主控不再发布 bot.primary_executor 委派 fact，协调者直接观察
-- controller_context。
do
    local main_file = assert(io.open("bot/legacy/main.lua", "r"))
    local main_source = main_file:read("*a")
    main_file:close()
    assert(main_source:find('"bot.primary_executor"', 1, true) == nil,
        "main must not publish the legacy executor delegation fact")
    assert(main_source:find('"bot.controller_context"', 1, true) ~= nil,
        "main must publish the controller context fact")
    local coordinator_file = assert(io.open("bot/legacy/primary_coordinator.lua", "r"))
    local coordinator_source = coordinator_file:read("*a")
    coordinator_file:close()
    assert(coordinator_source:find('"bot.controller_context"', 1, true) ~= nil,
        "the coordinator must observe the controller context fact")
end

print("primary coordinator release, growth and workflow gates: ok")
