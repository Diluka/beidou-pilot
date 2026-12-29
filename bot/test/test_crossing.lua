package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- 真实调度入口 → Handler → movement → 调度终态。仅替换跨会话通道、日志和游戏事实。
local executor = require("lib.movement.executor")
local protocol = require("lib.agent.protocol")
local fixture = dofile("bot/test/fixtures/synthetic.lua")
local script = setmetatable({
    require = function(name)
        if name == "lib.io" then return {event = function() end} end
        return require(name)
    end,
}, {__index = _G})
assert(loadfile("bot/agent_scheduler.lua", "t", script))()

local function setup()
    local from, to = fixture.map_id, 101000000
    local portal = {index = 3, name = "east", x = 60, y = 110, target_map_id = to, type = 2}
    local character = {x = 60, y = 100, hp = 50, on_ground = true}
    local input = {slots = {move_x = {}, move_y = {}, jump = {}}}
    local facts, events, state = {}, {}, {}
    local test = {
        portal = portal, portals = {portal}, input = input, up = 0, to = to, character = character,
        world = {ready = true, map_id = from, scene_generation = 1, character = character},
        request = {
            kind = "navigate", request_id = "leg:1", command_id = "move", version = 1,
            target_kind = "crossing", map_id = from, target_map_id = to, portal = "east", x = 60, y = 110,
        },
    }
    test.scene = {
        map_id = from, scene_generation = 1,
        terrain = {status = "available", portals = test.portals, navigation = fixture.navigation},
    }
    local function publish(topic, value)
        assert(protocol.flat(value))
        facts[topic] = {value = value}
        return true
    end
    local function event(topic, value)
        if topic == protocol.result_topic("movement") then
            events[#events + 1] = {topic = topic, value = value}
            test.result = value
        end
        return true, 1
    end
    local env = {
        now = 0, script_id = "movement", event = event, publish = publish,
        read = function(topic) return facts[topic] end,
        observe = function() return test.world end,
        scene = function() return test.scene end,
        await_vertical = function() return not test.busy end,
        velocity = function() return test.velocity or 0 end,
        movement = function() return test.motion end,
        player = {
            status = function() return input end,
            stop = function(scope)
                assert(scope == "owned")
                input.moving_x, input.moving_y = nil, nil
                input.slots.jump.input_action = nil
                return true
            end,
            jump = function(pressed)
                if pressed ~= false then test.jumps = (test.jumps or 0) + 1 end
                input.slots.jump.input_action = pressed ~= false
                return true
            end,
            move = function(direction, mode)
                if direction == "up" then
                    assert(mode == "protected")
                    test.up = test.up + 1
                    if test.reject then return false end
                    input.moving_y = direction
                else
                    input.moving_x = direction
                end
                return true
            end,
        },
    }
    local ctx = {
        state = {}, tick = {}, game = {player = env.player, world = test.world},
        shared = {read = env.read, publish = publish},
        events = {
            publish = event,
            poll = function()
                local batch = events
                events = {}
                return {events = batch}
            end,
        },
    }
    function test.tick(delay)
        env.dialog_open = test.dialog_open
        env.now = env.now + (delay or 0.1)
        ctx.tick.time, ctx.tick.scene_generation = env.now, test.world.scene_generation
        publish("agent.goal.request", test.request)
        if test.cancel then publish("agent.goal.cancel", {request_id = test.request.request_id}) end
        if delay and delay > 1 then facts["agent.state.movement"], facts["agent.ack.movement"] = nil, nil end
        assert(script.main(ctx) == true)
        assert(executor.step(state, env))
        test.goal = facts["agent.goal.status"].value
        local movement = facts[protocol.state_topic("movement")]
        test.movement = movement and movement.value
    end
    function test.trigger()
        test.tick()
        test.tick(0.2)
        assert(test.up == 1 and not test.result)
    end
    return test
end

local t = setup()
t.request.maintenance, t.dialog_open = true, true
t.tick()
t.tick()
assert(t.result.reason == "dialog_open" and not t.input.moving_x and t.up == 0)

t = setup()
t.request.maintenance = true
t.trigger()
t.dialog_open, t.world.map_id, t.world.scene_generation = true, t.to, 2
t.tick()
t.tick()
t.tick()
assert(t.goal.state == "done" and t.up == 1, "到图后弹窗不能抹掉已通过门户的结果")

t = setup()
t.character.x = 10
t.tick()
assert(t.input.moving_x == "right" and t.up == 0)
t.character.x, t.velocity = 60, 20
t.tick()
t.tick(0.2)
assert(not t.input.moving_x and t.up == 0 and not t.result)
t.velocity, t.busy = 0, true
t.tick()
assert(t.up == 0)
t.busy = false
t.tick()
assert(t.input.moving_y == "up" and not t.result)
t.tick(0.25)
assert(not t.input.moving_y and t.up == 1)
t.world.map_id, t.world.scene_generation, t.scene = t.to, 2, nil
t.input.slots.move_y.protection_releasing = true
t.tick(4) -- 转场暂停超过调度器常规心跳期限。
assert(t.goal.state == "active" and not t.result)
t.input.slots.move_y.protection_releasing = false
t.tick()
t.tick()
assert(t.result.status == "arrived" and t.goal.state == "done" and t.up == 1)

for _, change in ipairs({
    function(s) s.portal.name = "wrong" end,
    function(s) s.portal.x = 61 end,
    function(s) s.portal.target_map_id = 10000 end,
    function(s) s.portal.malformed = true end,
    function(s) s.portal.script = "pay" end,
    function(s) s.portal.type = 0 end,
    function(s) s.scene.scene_generation = 4 end,
    function(s) s.portals[2] = s.portal end,
    function(s) s.portals[2] = {name = "overlap", type = 2, x = 65, y = 100} end,
}) do
    t = setup()
    change(t)
    t.tick()
    t.tick()
    assert(t.goal.state == "failed" and t.up == 0 and not t.input.moving_x)
end

t = setup()
t.request.target_map_id = t.request.map_id
t.tick()
assert(t.goal.state == "failed" and t.up == 0)

t = setup()
t.trigger()
t.world.map_id, t.world.scene_generation = 123, 2
t.tick()
t.tick()
assert(t.result.reason == "unexpected_destination" and not t.input.moving_y)

t = setup()
t.trigger()
t.world.map_id = t.to
t.tick()
t.tick()
assert(t.result.reason == "portal_result_unconfirmed")

t = setup()
t.trigger()
for _ = 1, 35 do t.tick() end
assert(t.goal.state == "failed" and t.goal.reason == "portal_timeout" and t.up == 1 and not t.input.moving_y)

t = setup()
t.trigger()
t.world.map_id, t.world.scene_generation = t.to, 2
t.input.slots.move_y.protection_releasing = true
for _ = 1, 35 do t.tick() end
assert(t.goal.state == "failed" and t.goal.reason == "portal_release_unconfirmed" and t.up == 1)

t = setup()
t.trigger()
t.cancel, t.input.slots.move_y.protection_releasing = true, true
t.tick()
assert(not t.input.moving_y and not t.result and t.goal.state == "cancelling")
t.input.slots.move_y.protection_releasing = false
t.tick()
t.tick()
assert(t.goal.state == "cancelled" and t.result.status == "cancelled" and t.up == 1)

t = setup()
t.trigger()
t.request = {kind = "navigate", request_id = "point:2", target_kind = "point", x = 90, y = 100}
t.tick()
assert(not t.input.moving_y and not t.input.moving_x)
t.tick()
assert(t.result.status == "cancelled" and t.result.reason == "superseded")
t.tick()
assert(t.input.moving_x == "right" and t.up == 1)

t = setup()
t.reject = true
t.tick()
t.tick(0.2)
t.tick()
assert(t.up == 1 and t.goal.reason == "portal_input_failed")

-- #986: start at the P6 runup of the real westbound route. Above the gap
-- and during the descent there is no platform projection for several ticks.
local function forest_jump(portal_x)
    local forest = dofile("bot/test/fixtures/map_103020000.lua")
    local s = setup()
    s.world.map_id, s.scene.map_id, s.request.map_id = forest.map_id, forest.map_id, forest.map_id
    s.scene.terrain.navigation = forest.navigation
    s.portal.name, s.portal.x, s.portal.y, s.portal.target_map_id = "west00", portal_x, 575, 103010000
    s.request.portal, s.request.x, s.request.y, s.request.target_map_id = "west00", portal_x, 575, 103010000
    s.motion = {max_speed = 125, max_jump_height = 77.00625}
    s.character.x, s.character.y = 3669, 335
    s.tick(0)
    s.tick(0.15)
    s.tick(0.03)
    assert(s.input.moving_x == "left")
    s.character.x, s.velocity = 3577, -125
    s.tick(0.82)
    assert(s.jumps == 1 and s.input.slots.jump.input_action)
    s.character.on_ground, s.character.x, s.character.y = false, 3573, 318
    s.tick(0.03)
    s.character.x, s.character.y = 3551, 262
    s.tick(0.18)
    assert(s.movement.phase == "executing" and s.movement.edge_phase == "flight" and not s.movement.platform)
    assert(s.input.moving_x == "left" and s.input.slots.jump.input_action)
    return s
end

for _, x in ipairs({2412, 3464}) do
    t = forest_jump(x)
    t.character.x, t.character.y = 3532, 264
    t.tick(0.15)
    assert(t.input.moving_x == "left" and not t.input.slots.jump.input_action)
    t.character.x, t.character.y = 3487, 442
    t.tick(0.36)
    assert(t.input.moving_x == "left" and t.movement.edge_phase == "flight")
    t.character.on_ground, t.character.x, t.character.y = true, 3464, 575
    t.tick(0.2)
    assert(t.jumps == 1 and not t.input.moving_x and not t.result and t.up == 0,
        "landing is not a confirmed crossing at x=" .. x)
    t.velocity = 0
    if x == 2412 then
        t.tick()
        assert(t.input.moving_x == "left" and t.movement.platform == 1 and not t.result)
    else
        -- If the landing itself is the portal approach, still require a map change.
        t.trigger()
        t.world.map_id, t.world.scene_generation = 103010000, 2
        t.tick()
        t.tick()
        assert(t.result.status == "arrived" and t.up == 1)
    end
end

for _, cancel in ipairs({true, false}) do
    t = forest_jump(2412)
    if cancel then t.cancel = true else t.world.scene_generation = 2 end
    t.tick()
    assert(not t.input.moving_x and not t.input.slots.jump.input_action)
    t.tick()
    assert(t.result.reason == (cancel and "goal_cancelled" or "portal_result_unconfirmed"))
    assert(t.up == 0 and t.jumps == 1)
end

print("navigation crossing tests passed")
