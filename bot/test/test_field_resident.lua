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

-- 自主激活：controller_state 决定是否运行，retire 时以 done 交接；主控不再委派 hunt。
do
    local controller = {busy = false, mode = "hunt"}
    local retire
    local runs, projections = 0, 0
    local ctx2 = {state = {}, tick = {time = 1, script_id = "autohunter", session_status = function()
        return {control_released = true}
    end}, shared = {read = function(topic)
        if topic == "bot.controller_state" then return {value = controller} end
        if topic == "bot.behavior_retire" then return retire and {value = retire} end
    end, publish = function(topic, value)
        assert(topic == "bot.field.hunt" and value.generation == nil)
        projections = projections + 1
    end}, game = {world = {ready = true, map_id = fixture.map_id, scene_generation = 3},
        character = {id = 7, hp = 30, x = 20, y = 100}, player = {stop = function() return true end}},
        scene = {terrain = {status = "available", navigation = fixture.navigation}}}
    local auto_step = function(frame) assert(frame.state ~= ctx2.state); runs = runs + 1 end
    assert(field.autonomous_entry(ctx2, "hunt", auto_step) == true and runs == 1 and projections == 1)
    controller.busy = true
    assert(not field.autonomous_entry(ctx2, "hunt", auto_step) and projections == 1)
    controller.busy = false
    retire = {hunt = "autohunter"}
    local active, status = field.autonomous_entry(ctx2, "hunt", auto_step)
    assert(active == "done" and status == "supply_handoff" and not ctx2.state.field_phase)
end

-- 自主请求参数（R1e）：follow 的 target 由插件从 controller_state 取得后注入
-- 行为阶段，跟随逻辑才能在 frame.state.bot.target 上解析 owner。
do
    local follow_projections = 0
    local ctx3 = {state = {}, tick = {time = 1, script_id = "autofollow", session_status = function()
        return {control_released = true}
    end}, shared = {read = function() return nil end, publish = function(topic, value)
        assert(topic == "bot.field.follow" and value.generation == nil)
        follow_projections = follow_projections + 1
    end}, game = {world = {ready = true, map_id = fixture.map_id, scene_generation = 3},
        character = {id = 7, hp = 30, x = 20, y = 100}, player = {stop = function() return true end}},
        scene = {terrain = {status = "available", navigation = fixture.navigation}}}
    local observed
    local follow_step = function(frame) observed = frame.state.bot.target end
    assert(field.autonomous_main(ctx3, "follow", follow_step, nil, true, {target = "Alice"})
        and observed == "Alice" and follow_projections == 1,
        "autonomous request target must reach the behavior phase")
end

do
    local file = assert(io.open("bot/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find("bot.field.hunt", 1, true) ~= nil,
        "main must read the autonomous hunt projection")
    assert(source:find("delegate_hunt", 1, true) == nil, "main must not delegate hunt goals")
    assert(source:find('"bot.controller_state"', 1, true) ~= nil,
        "main must publish the controller state fact")
    assert(source:find("follow_quiesced", 1, true) ~= nil,
        "main must wait for autonomous follow to release")
    assert(source:find("field_authorized", 1, true) == nil,
        "follow must no longer keep goal delegation")
    assert(source:find("delegate_follow", 1, true) == nil,
        "main must not delegate follow goals")
    assert(source:find('"bot.field.follow"', 1, true) ~= nil,
        "main must read the autonomous follow projection")
end

print("field resident contract ok")
