package.path = "bot/?.lua;" .. package.path
local fixture = dofile("bot/test/fixtures/synthetic.lua")
local field = require("lib.field_resident")
local released, stops, projections = true, 0, 0
local goal = {kind = "hunt", character_id = 7, generation = 1, scene_generation = 3,
    executor_session_id = "hunter", status = "ready"}
local ctx = {state = {}, tick = {time = 1, script_id = "hunter", session_status = function()
    return {control_released = released}
end}, shared = {read = function()
    return {session_id = "resident-primary-goal", value = goal}
end, publish = function(topic, value)
    assert(topic == "bot.field.hunt" and value.generation == goal.generation)
    projections = projections + 1
end}, game = {world = {ready = true, map_id = fixture.map_id, scene_generation = 3},
    character = {id = 7, hp = 30, x = 20, y = 100}, player = {stop = function(scope)
        assert(scope == "owned")
        stops = stops + 1
        return true
    end}}, scene = {terrain = {status = "available", navigation = fixture.navigation}}}
local first_phase
local function step(frame, world, ensure_mover)
    assert(frame.state ~= ctx.state and world.character.platform ~= nil and ensure_mover())
    if projections == 0 then first_phase = frame.state
    else assert(frame.state ~= first_phase) end
end
assert(field.main(ctx, "hunt", step) and projections == 1)
ctx.game.character.hp = 0
assert(not field.main(ctx, "hunt", step) and stops == 1 and not ctx.state.field_phase)
ctx.game.character.hp, released = 30, false
goal.generation = 2
assert(not field.main(ctx, "hunt", step) and projections == 1)
released = true
goal.executor_session_id = "another-hunter"
assert(not field.main(ctx, "hunt", step) and projections == 1)
goal.executor_session_id = "hunter"
assert(field.main(ctx, "hunt", step) and projections == 2)
print("field resident contract ok")
