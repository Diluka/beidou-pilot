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
print("behavior_session: authorization and release ok")
