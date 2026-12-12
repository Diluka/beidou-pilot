-- 跑正式 scheduler 和 movement 入口，只替换时钟、客户端事实、总线与按键。
local function session(path)
    local sandbox = setmetatable({}, {__index = _G})
    assert(loadfile(path, "t", sandbox))()
    return sandbox.main
end
local schedule, move = session("bot/agent_scheduler.lua"), session("bot/agent_movement.lua")
local function scenario(root)
    local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
    nav.platforms = {
        {index = 1, left = 0, right = 300, segments = {0, 300, 100, 100}, open_left = true, open_right = true},
        {index = 2, left = 100, right = 200, segments = {100, 200, 40, 40}, open_left = true, open_right = true},
    }
    nav.ropes, nav.walls = {}, {}
    nav.candidates = {walk = {}, step = {}, drop = {}, jumpup = {1, 2, 150, 150, 60}, rope = {}}
    local data = {status = "available", navigation = nav, monster_spawns = {}}
    local scene = {map_id = 1, scene_generation = 1, character_id = 7, terrain = data, ready = true}
    local c = {id = 7, x = 20, y = 100, on_ground = true, hp = 100}
    local mobs = {{x = 60, y = 100, active = true}}
    local game = {character = c, world = scene, scene = {monsters = mobs, monsters_complete = true}}
    local facts, queue = {["agent.goal.request"] = {kind = "idle", epoch = "boot"}}, {}
    local e = {scene = scene, data = data, mobs = mobs, c = c, game = game, facts = facts, accepts = 0}
    local shared = {
        read = function(topic) if facts[topic] ~= nil then return {value = facts[topic]} end end,
        publish = function(topic, value)
            assert(topic ~= "agent.task.combat", "refuge must not start combat")
            facts[topic] = value
            return true
        end,
    }
    local events = {
        publish = function(topic, value)
            if topic == "idle.refuge" then e.reason = value.reason end
            if topic == "movement.accept" then e.accepts = e.accepts + 1 end
            if topic == "movement.result" then e.result = value.status end
            queue[#queue+1] = {topic = topic, value = value}
            return true
        end,
        poll = function() local batch = queue; queue = {}; return {events = batch} end,
    }
    game.player = {
        move = function(dir) e.held = dir; return true end,
        jump = function(held) e.jump = held ~= false; return true end,
        stop = function(scope) assert(scope == "owned"); e.held, e.jump = nil, false; return true end,
    }
    local function context(id)
        return {state = {bot_root = root or "tmp/bot-test-build"}, tick = {script_id = id},
            game = game, scene = scene, shared = shared, events = events}
    end
    local s, m = context("scheduler"), context("movement")
    function e.tick(time, skip_move)
        s.tick.time, m.tick.time = time, time
        assert(schedule(s))
        if not skip_move then assert(move(m), m.state.movement_error) end
        return facts["agent.task.movement"]
    end
    return e
end

local e = scenario()
assert(not e.tick(0) and not e.tick(4.99))
local first = e.tick(5)
assert(first.platform == 2 and first.slots == "move" and e.reason == "moving_platform")
assert(e.tick(6).task_id == first.task_id and e.accepts == 1, "one route across scans")
e.c.x, e.c.y = 150, 40
e.tick(6.1); e.tick(6.2); e.tick(6.3)
assert(e.result == "arrived" and e.reason == "safe_platform" and not e.held and not e.jump)
e.tick(8)
assert(e.accepts == 1, "safe landing stays put")
e.c.on_ground, e.c.y = false, 100
e.tick(9)
assert(e.accepts == 1 and e.reason == "waiting_landing")
e.c.on_ground = true
assert(e.tick(10).task_id ~= first.task_id, "reselect after knockback")
e.facts["agent.goal.request"] = {kind = "idle", epoch = "stop"}
e.tick(10.1)
assert(e.result == "cancelled" and not e.held and not e.jump)
e.tick(15)
assert(e.accepts == 2)
e.tick(15.2)
assert(e.accepts == 3)
e.facts["agent.goal.request"] = {kind = "navigate", request_id = "manual", target_kind = "point", x = 10, y = 100}
assert(e.tick(15.3).x == 10 and e.facts["agent.goal.status"].request_id == "manual")
e.tick(23)
assert(e.accepts == 4, "an external request never competes with refuge")

e = scenario()
e.mobs[1].active = false
e.tick(0)
assert(not e.tick(5) and e.reason == "clear")
e.scene.scene_generation = 2
e.data.monster_spawns[1] = {x = 20, y = 100}
assert(not e.tick(6) and not e.tick(10))
assert(e.tick(11).platform == 2, "avoid static spawn even between waves")
e.mobs[1] = {x = 120, y = 40}
e.tick(12)
assert(e.result == "cancelled" and not e.held, "target now occupied")
e.tick(13)
assert(e.accepts == 1 and e.reason == "no_refuge")
e.mobs[1].x = nil
e.tick(14)
assert(e.reason == "monster_unlocated")
e.game.scene.monsters_complete = false
e.tick(15)
assert(e.reason == "observation_unavailable" and e.accepts == 1)

e = scenario()
e.tick(0)
e.tick(5, true)
e.facts["agent.goal.request"] = nil
e.tick(5.1)
assert(not e.held and not e.jump and e.result == "cancelled", "cancel before first movement tick")
e.tick(20)
assert(e.accepts == 1, "missing manager is not idle")

e = scenario()
e.tick(0)
e.facts["agent.profession.allocating"] = true
e.tick(2)
e.facts["agent.profession.allocating"] = false
assert(not e.tick(12) and not e.tick(14.9), "allocation pauses the idle clock")
assert(e.tick(15).platform == 2)
e.scene.scene_generation = 2
e.tick(15.1)
assert(e.result == "cancelled" and not e.held and not e.jump, "discard old scene route")
e.c.hp = 0
e.tick(25)
assert(e.accepts == 1)
e.c.hp = 100
e.tick(26)
e.tick(31, true)
e.tick(35, true) -- 没有执行体回应，调度器确认 executor_missing。
e.tick(35.1, true)
assert(e.reason == "no_refuge", "skip the failed target")
e.tick(46)
assert(e.accepts == 2, "retry after cooldown")

local root = "tmp/bot-test-build/idle"
assert(os.execute("mkdir -p " .. root))
local config = assert(io.open(root .. "/config.conf", "w"))
config:write("idle_refuge_delay=0\n")
config:close()
e = scenario(root)
assert(not e.tick(0) and not e.tick(100), "automatic refuge can be disabled")
assert(os.remove(root .. "/config.conf"))

-- 高台只能经本图门户到达，选点和执行必须使用相同的场景图。
e = scenario()
local nav = e.data.navigation
nav.platforms[2].segments = {100, 200, -60, -60}
nav.candidates.jumpup = {}
e.data.portals = {
    {index = 1, name = "low", type = 2, x = 20, y = 100, target_name = "high", target_map_id = 1},
    {index = 2, name = "high", type = 0, x = 150, y = -60},
}
e.tick(0)
assert(e.tick(5).platform == 2 and e.reason == "moving_platform")
e.tick(5.2)
assert(e.held == "up")

e = scenario()
nav = e.data.navigation
nav.platforms[2].segments = {100, 200, -60, -60}
nav.candidates.jumpup = {}
nav.ropes = {{index = 1, x = 150, y1 = -60, y2 = 100, platforms = {2, -60, 1, 100}}}
e.data.portals = {
    {index = 1, name = "left", type = 2, x = 20, y = 100, target_name = "right", target_map_id = 1},
    {index = 2, name = "right", type = 0, x = 260, y = 100},
}
e.data.monster_spawns = {{x = 110, y = -60}}
e.tick(0)
local rope = e.tick(5)
assert(rope.goal_kind == "rope" and rope.y == 20 and rope.rope == 1, "no safe platform; choose clear rope")
e.c.x, e.c.y, e.c.on_ground, e.c.on_rope = 150, 20, false, true
e.tick(5.1); e.tick(5.2); e.tick(5.3)
assert(e.result == "arrived" and e.reason == "safe_rope" and not e.held and not e.jump)
e.tick(8)
assert(e.accepts == 1)
e.c.on_rope = false
e.tick(9)
assert(e.reason == "waiting_landing", "proximity without attachment is not safe")
e.c.y, e.c.on_ground = 100, true
e.mobs[1] = {x = 150, y = 20}
e.tick(10)
assert(e.accepts == 1 and e.reason ~= "safe_rope", "occupied rope must not be selected")

-- 东部草丛：有地面怪短时无法投影。不能在攀绳途中撤单，也不能从安全平台跳下去找绳。
e = scenario()
nav = e.data.navigation
nav.platforms[2].segments = {100, 200, -60, -60}
nav.candidates.jumpup = {}
nav.ropes = {{index = 1, x = 150, y1 = -60, y2 = 100, platforms = {2, -60, 1, 100}}}
e.tick(0)
assert(e.tick(5).platform == 2)
e.c.x, e.c.y, e.c.on_ground, e.c.on_rope = 150, 40, false, true
e.mobs[1].y = -100
e.tick(6, true)
assert(e.facts["agent.control.movement"].action == "run", "don't interrupt the climb")
e.c.y, e.c.on_ground, e.c.on_rope = -60, true, false
e.mobs[1].y = 100
e.tick(6.1); e.tick(6.2); e.tick(6.3)
assert(e.reason == "safe_platform")
e.mobs[1].y = -100
e.tick(8)
assert(e.reason == "monster_unlocated" and e.accepts == 1)
e.mobs[1].y = 100
e.tick(9)
assert(e.reason == "safe_platform" and e.accepts == 1)
e.c.y, e.c.on_ground, e.c.on_rope = -20, false, true
e.facts["agent.goal.request"] = {kind = "idle", epoch = "stop-on-rope"}
e.tick(10)
assert(e.tick(15).rope == 1 and e.held == "down" and not e.jump, "resume on the same rope without jumping off")
e.c.y = 20
e.tick(15.1); e.tick(15.2); e.tick(15.3)
assert(e.reason == "safe_rope" and not e.held and not e.jump)
print("idle refuge integration tests passed")
