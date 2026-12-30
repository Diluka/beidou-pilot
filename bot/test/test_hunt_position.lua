package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local position = require("lib.hunt.position")
local protocol = require("lib.agent.protocol")
local opportunities = require("lib.hunt.opportunity")
local handler = require("lib.agent.hunt_handler")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.terrain_left, nav.terrain_right, nav.walls, nav.ropes = -700, 700, {}, {}
nav.platforms =
    { { index = 1, left = -700, right = 700, open_left = true, open_right = true, segments = { -700, 700, 100, 100 } } }
for k in pairs(nav.candidates) do
    nav.candidates[k] = {}
end
local graph = assert(require("lib.movement.graph").build({ navigation = nav }))
local c = {
    id = 7,
    x = 0,
    y = 100,
    on_ground = true,
    on_rope = false,
    magic_origin_is_caster = true,
    job = 230,
    hp = 100,
    max_hp = 100,
    mp = 70,
    skills_complete = true,
    skills = {
        [2001005] = { level = 20, resource = { mpCon = 20, mad = 40 } },
        [2301004] = { level = 20, resource = { mpCon = 24 } },
    },
}
local world = { map_id = 1, scene_generation = 2, ready = true, character = c, monsters_complete = true, mobs = {} }
local shot = {
    skill_id = 9,
    mp_cost = 10,
    mob_count = 2,
    effects = {
        {
            target = "monster",
            origin = "caster",
            obstruction = "ignore_terrain",
            geometry = { kind = "rectangle", min_x = 0, max_x = 150, min_y = -70, max_y = 20 },
        },
    },
}
local offer =
    { kind = "attribute", skill_id = 2301004, min_x = 60, max_x = 660, min_y = -100, max_y = 300, remaining_ms = 1500, mp = 24 }
local peer = { id = 8, x = 360, y = 100, platform = 1, active = true, offers = { offer } }
local peers = { peer }
local options = { speed = 125 }
local function compare() return position.compare(graph, world, shot, 1, options, peers, 42) end
local function mob(id, x)
    return { object_id = id, x = x, y = 100, template_id = 10, active = true, attack_rect = {
        left = x - 9,
        right = x + 9,
        top = 68,
        bottom = 100,
    } }
end
world.mobs = { mob(1, 140) }
local best, audit = compare()
assert(best and best.peer == 8 and best.x == 80 and best.damage == 1 and audit.stay == 1 and audit.reason == "coverage")
peer.offers = {}
local stay, why = compare()
assert(not stay and why.reason == "continue")
world.mobs = { mob(1, 140), mob(2, -255), mob(3, -260) }
local group = assert(compare())
assert(group.x < 0 and group.damage == 2)
local narrow = shot
shot = {
    skill_id = 2321008,
    mob_count = 3,
    effects = {
        {
            target = "monster",
            origin = "caster",
            obstruction = "ignore_terrain",
            geometry = { kind = "rectangle", min_x = -400, max_x = 400, min_y = -200, max_y = 200 },
        },
    },
}
world.mobs = {}
for i, x in ipairs({ -214, -213, -212, 190, 212, 213 }) do
    world.mobs[i] = mob(i, x)
end
peer.x = 210
assert(compare().x < 0, "同分时不选右侧已投入的一群")
peer.x = -210
assert(compare().x > 0, "同分时不选左侧已投入的一群")
peer.x, shot = 360, narrow
peer.offers = { offer }
world.mobs = { mob(1, 140) }
offer.remaining_ms = 640
assert(not compare())
offer.remaining_ms = 1500
offer.min_x = 200
assert(not compare())
offer.min_x = 60
peer.id = 11
local support = assert(compare())
assert(support.peer == 11 and support.kind == "attribute" and support.skill == 2301004)
options.band = { x_min = -700, x_max = 70 }
assert(not compare())
options.band = nil
graph.walls = { 55, 0, 100 }
assert(not compare())
graph.walls = {}
world.mobs[2] = mob(2, 55)
assert(not compare())
world.mobs[2] = nil
c.on_ground = false
assert(not compare())
c.on_ground = true
peers = nil
assert(not compare())
peers = { peer }
-- 保留真实寻路和指挥器，只替换已有机会和执行反馈。关键段不抢，落地后重读，途中撤回不追旧点。
local read = opportunities.read
opportunities.read = function() return peers end
local goal = {
    id = "goal",
    tasks = { "move", "fight" },
    spec = { request_id = "r", character_id = 7, map_id = 1, scene_generation = 2, hp_floor = 0.4 },
}
handler.start(goal)
world.mobs = {}
local order, redirect, arrived, scans = nil, false, false, 0
local env = {
    now = 0,
    character = c,
    observe = function() return world end,
    scene = function() return { terrain = { status = "available", navigation = nav } } end,
    movement = function() return { max_speed = 125 } end,
    publish = function(_, value)
        order = value
        return true
    end,
    event = function(topic, value)
        assert(protocol.flat(value))
        if topic == "hunt.position" then scans = scans + 1 end
    end,
}
function env.read(topic)
    if not order or topic ~= "agent.state.movement" and topic ~= "agent.state.combat" then return end
    local moving = topic == "agent.state.movement"
    return {
        value = {
            request_id = "r",
            goal_id = "goal",
            task_id = moving and "move" or "fight",
            hunt_version = order.version,
            phase = moving and (arrived and "arrived" or "executing") or "area_empty",
            can_redirect = redirect,
        },
    }
end
local function step(dt)
    env.now = env.now + dt
    assert(not handler.update(goal, env))
    return order.reason
end
assert(step(0) == "nearby" and step(0.6) == "nearby" and scans == 0)
redirect = true
world.mobs = { mob(1, 140) }
assert(step(0.1) == "support_position" and order.x == 80)
c.x, world.mobs = 10, { mob(1, 107) }
assert(step(0.1) == "position_recheck", "预期进攻机会消失时不照旧追人")
c.x, world.mobs = 0, {}
assert(step(2.1) == "support_position")
peer.x = 400
offer.min_x = 100
assert(step(0.1) == "position_recheck")
peer.x = 360
offer.min_x = 60
assert(step(2.1) == "support_position")
peers = nil
assert(step(0.1) == "position_recheck")
peers = { peer }
assert(step(2.1) == "support_position")
c.hp = 99
assert(step(0.1) == "position_recheck")
assert(step(2.1) == "support_position")
c.x = 75
arrived = true
assert(step(0.1) == "position_reached" and order.phase == "fight")
opportunities.read = read
c.x = 0
for i = 1, 40 do
    world.mobs[i] = mob(i, i % 2 == 0 and 150 + i or -245 - i)
end
local start = os.clock()
for _ = 1, 200 do
    local _, a = compare()
    assert(a.points <= 8)
end
print(string.format("local position: 40 mobs, 200 scans, %.1f us/scan", (os.clock() - start) * 5000))
