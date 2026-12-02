local gate = require("lib.behavior_session")
local function fixture(kind)
    local goal = {generation = 1, kind = kind, status = "ready", executor_session_id = "exec",
        character_id = 7, scene_generation = 10}
    local fact = {session_id = "resident-primary-goal", value = goal}
    local events, state = {}, {}
    local context = {tick = {script_id = "exec", session_status = function(id)
        assert(id == "exec"); return {control_released = true}
    end}, game = {character = {id = 7}, player = {
        stop = function(scope) assert(scope == "owned"); events[#events + 1] = "stop" end}},
        shared = {read = function(topic) assert(topic == "bot.primary_goal"); return fact end}}
    local scene = 10
    local function step()
        return gate.step(context, state, kind, scene, function()
            events[#events + 1] = "run"
        end, function() events[#events + 1] = "exit" end)
    end
    return goal, context, events, step, function(v) fact = v end, function(v) scene = v end
end
for _, kind in ipairs({"hunt", "follow", "navigate", "idle"}) do
    local goal, ctx, events, step, set_fact, set_scene = fixture(kind)
    assert(step())
    goal.generation = 2
    local ok, reason = step()
    assert(not ok and reason == "revoked" and table.concat(events, ",") == "run,stop,exit")
    assert(step() and table.concat(events, ",") == "run,stop,exit,run")
    set_scene(11)
    assert(not step() and table.concat(events, ",") == "run,stop,exit,run,stop,exit")
    set_scene(10)
    assert(not step()) -- once revoked, a one-shot stage cannot replay
    goal.generation = 3
    assert(step())
    set_fact({session_id = "impostor", value = goal})
    assert(not step())
    assert(not step())
    assert(table.concat(events, ",") == "run,stop,exit,run,stop,exit,run,stop,exit")
end
for _, field in ipairs({"executor_session_id", "kind", "status", "character_id", "scene_generation", "generation"}) do
    local goal, _, events, step = fixture("hunt")
    goal[field] = nil
    assert(not step() and #events == 0, field)
end
-- The stop request is not evidence that native input was released.
do
    local goal, ctx, events, step = fixture("navigate")
    local observation
    ctx.tick.session_status = function(id) assert(id == "exec"); return observation end
    assert(step())
    goal.generation = 2
    assert(not step())
    local ok, reason = step()
    assert(not ok and reason == "waiting_release")
    observation = {control_released = false}
    assert(not step())
    observation = {}
    assert(not step())
    assert(table.concat(events, ",") == "run,stop,exit")
    observation = {control_released = true}
    assert(step())
    assert(table.concat(events, ",") == "run,stop,exit,run")
end

-- 自主激活门禁（R1c）：插件按 enabled 自行 want；撤销时放键并丢弃阶段，重新激活
-- 换新 epoch/request_id；grant 前不运行；无仲裁时直接运行。
local function autonomous_fixture()
    local events = {}
    local status = {control_released = true}
    local context = {tick = {script_id = "worker", session_status = function() return status end},
        game = {player = {stop = function(scope) assert(scope == "owned"); events[#events + 1] = "stop"; return true end}},
        state = {behavior_arbiter = {enabled = true, granted = false, want = false, epoch = 0}}}
    local state = {}
    local enabled, scene = true, 10
    local function step()
        return gate.autonomous(context, state, "idle", scene, enabled, function()
            events[#events + 1] = "run"
            return "ran"
        end, function() events[#events + 1] = "exit" end)
    end
    return context, state, events, step, function(v) enabled = v end,
        function(v) scene = v end, function(v) status = v end
end

do
    local ctx, state, events, step, set_enabled, set_scene, set_status = autonomous_fixture()
    local arbiter = ctx.state.behavior_arbiter
    -- 未授权：want 已置、等待、不运行。
    local active, reason = step()
    assert(active == true and reason == "waiting" and #events == 0)
    assert(arbiter.want == true and state.active == true and arbiter.request_id ~= nil)
    local first_request = arbiter.request_id
    assert(first_request:find("behavior:idle:10:worker:1", 1, true) ~= nil,
        "autonomous lease id must use kind/generation/session/epoch")
    -- grant 后运行。
    arbiter.granted = true
    assert(step() == true and events[#events] == "run")
    -- 撤销：放键 + exit；放键确认前保持 waiting_release，disabled 期间不再运行。
    set_enabled(false)
    active, reason = step()
    assert(active == false and reason == "revoked")
    assert(events[#events - 1] == "stop" and events[#events] == "exit")
    local count = #events
    set_status({control_released = false})
    active, reason = step()
    assert(active == false and reason == "waiting_release")
    set_status({control_released = true})
    assert(step() == false and #events == count)
    -- 重新激活：换新 epoch/request_id，再次等待授权。
    set_enabled(true)
    active, reason = step()
    assert(active == true and reason == "waiting")
    assert(state.epoch == 2 and arbiter.request_id ~= first_request,
        "re-activation must use a fresh lease id")
    -- 场景代次变化：撤销并在新代次重新申请。
    arbiter.granted = true
    assert(step() == true)
    local before_scene_change = arbiter.request_id
    set_scene(11)
    active, reason = step()
    assert(active == false and reason == "revoked")
    active, reason = step()
    assert(active == true and reason == "waiting" and arbiter.request_id ~= before_scene_change)
    -- scene_generation 未知：保持禁用。
    set_scene(nil)
    assert(step() == false)
end

-- 无仲裁回退：enabled 时直接运行，撤销仍放键并丢弃阶段。
do
    local ctx, _, events, step, set_enabled = autonomous_fixture()
    ctx.state.behavior_arbiter = nil
    assert(step() == true and events[#events] == "run")
    set_enabled(false)
    local active, reason = step()
    assert(active == false and reason == "revoked"
        and events[#events - 1] == "stop" and events[#events] == "exit")
end


-- 自主激活条件（R1c/R1d）：controller_state 的 mode/busy 与 retire 事实决定。
do
    local facts = {}
    local ctx = {tick = {script_id = "worker"}, shared = {read = function(topic)
        local value = facts[topic]
        if value == nil then return nil end
        return {value = value}
    end}}
    assert(gate.autonomous_enabled(ctx, "hunt") == false,
        "missing controller_state must disable autonomy")
    facts["bot.controller_state"] = {busy = false, mode = "hunt"}
    assert(gate.autonomous_enabled(ctx, "hunt") == true)
    assert(gate.autonomous_enabled(ctx, "idle") == false, "mode must match the behavior kind")
    facts["bot.controller_state"] = {busy = true, mode = "hunt"}
    assert(gate.autonomous_enabled(ctx, "hunt") == false, "busy controller must disable autonomy")
    facts["bot.controller_state"] = {busy = false, mode = "hunt"}
    facts["bot.behavior_retire"] = {hunt = "worker"}
    assert(gate.autonomous_enabled(ctx, "hunt") == false, "retire fact must disable autonomy")
    facts["bot.behavior_retire"] = {hunt = "other"}
    assert(gate.autonomous_enabled(ctx, "hunt") == true)
end

print("behavior_session: authorization and release ok")
