package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local actions = dofile("bot/test/fixtures/weapon.lua")
local position = require("lib.hunt.position")
local range = require("lib.hunt_range")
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
-- 魔法也可能要求弹道；不能把所有缺射线的技能都当成投射机会。
c.skills[2001004] = { level = 10 }
shot = range.query(2001004, c)
peer.offers = {}
assert(select(2, range.evaluate(shot, c, world.mobs[1], "right", nil, world)) == "terrain_clearance_unknown")
assert(select(2, compare()).stay == 0)

for _, weapon in ipairs({
    { job = 300, skill = 3001005, id = 1452051, family = "bow", action = 3, ammo = 2060000, side = 1 },
    { job = 400, skill = 4001344, id = 1472061, family = "swordOL", action = 7, ammo = 2070015, side = -1 },
}) do
    c.job, c.level = weapon.job, 40
    c.attack_profile = { weapon_id = weapon.id, family = weapon.family, action_set = weapon.action, move_action = 4,
        actions = actions[weapon.family] }
    c.skills = { [weapon.skill] = { level = 10, resource = { mpCon = 14, bulletCount = 2 } } }
    local inventory = {
        status = "ok",
        checksums_valid = true,
        equipped = { { slot = -11, item_id = weapon.id } },
    }
    local side = weapon.side
    world.mobs = { mob(1, side * 160) }
    shot = range.query(weapon.skill, c, inventory)
    assert(select(2, compare()).stay == 0, "缺弹药不能计作几何机会")
    inventory.items = { { item_id = weapon.ammo, quantity = 50 } }
    shot = range.query(weapon.skill, c, inventory)
    local move, current = compare()
    assert(not move and current.stay == 1 and current.attack == weapon.skill, "原地几何可射")
    local direction = side == 1 and "right" or "left"
    assert(range.evaluate(shot, c, world.mobs[1], direction, nil, world) == "unknown", "预测不授权出手")

    world.mobs[2] = mob(2, side * 175)
    assert(select(2, compare()).stay == 1, "允许同向替选，仍受单攻上限约束")
    options.band = { x_min = -170, x_max = 170 }
    assert(select(2, compare()).stay == 0, "不可替选区外对象")
    options.band = { x_min = -200, x_max = 200 }
    assert(select(2, compare()).stay == 1, "可替选区内对象")
    options.types = { [10] = true }
    world.mobs[2].template_id = 11
    assert(select(2, compare()).stay == 0, "主攻后方的非目标不能替选")
    world.mobs[2] = mob(2, side * 120)
    world.mobs[2].template_id = 11
    assert(select(2, compare()).stay == 1, "同区同层挡在主攻前的怪允许替选")
    options.types = nil
    options.band = nil
    assert(not shot.free_aim and not shot.interchangeable and not shot.may_redirect)

    world.mobs[2] = mob(2, side * 25)
    assert(select(2, compare()).stay == 0, "近身挥击封锁同向远怪")
    world.mobs[2].attack_rect = nil
    assert(select(2, compare()).stay == 0, "缺少干扰对象受击框不能证明可射")
    world.mobs = { mob(1, side * 50) }
    assert(select(2, compare()).stay == 0, "投射近端有分歧或不在射程时不计机会")
    world.mobs[2] = mob(2, side * 55)
    local retreat = assert(compare())
    assert(retreat.x * side < 0 and retreat.damage == 1, "搜索退开后的可射位置也允许同向替选")

    world.mobs = { mob(1, side * 240) }
    peer.offers = { offer }
    offer.min_x, offer.max_x = side == 1 and 60 or -660, side == 1 and 660 or -60
    local next_point, before = compare()
    assert(before.stay == 0 and next_point.x == side * 80 and next_point.damage == 1)
    assert(next_point.prediction.recheck and next_point.prediction.effects[1].targets[1].status == "unknown")
    peer.offers = {}
end
peers = nil
assert(not compare())
