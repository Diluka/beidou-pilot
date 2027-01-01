package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local actions = dofile("bot/test/fixtures/weapon.lua")
local boss = require("lib.lpq.boss")
local range = require("lib.hunt_range")
local field = require("lib.lpq.field")

local function mob(template, object, x) return { template_id = template, object_id = object, x = x, y = 0 } end

-- 七关按左侧绳梯从低到高推进，不因遍历顺序、右边掉票或第一只鱼出现而漏掉上层。
local low, mid, high = mob(9300170, 1, 224), mob(9300169, 2, 219), mob(9300171, 3, 228)
local fish, add = mob(9300010, 4, 1), mob(9300009, 5, -82)
local seen = {}
local rat, _, enemy, count = boss.observe(7, { high, fish, mid, add, low }, -90, seen)
assert(rat == low and enemy == add and count == 1)
low.hp_percent = 0
add.active = false
rat, _, enemy, count = boss.observe(7, { high, low, mid, fish, add }, -90, seen)
assert(rat == mid and enemy == fish and count == 1)
rat, _, enemy, count = boss.observe(7, { high, mob(9300010, 6, 10), mob(9300010, 7, 20) }, 0, seen)
assert(rat == high and enemy.object_id == 6 and count == 3)
rat, _, enemy, count = boss.observe(7, {}, 0, seen)
assert(not rat and not enemy and count == 3)
local _, _, missing, _, alive = boss.observe(7, { { template_id = 9300010, object_id = 7 } }, 0, seen)
assert(not missing and alive)

local last = mob(9300006, 8, 588)
local alishar = mob(9300012, 9, 941)
for id = 9300015, 9300017 do
    local minion = mob(id, id, 690)
    rat, _, enemy, count = boss.observe(9, { high, fish, alishar, minion, last }, 680, {})
    assert(rat == last and enemy == minion and count == 1)
    local trigger, _, guard, _, _, ids = boss.observe(9, { last, alishar, minion, fish }, 941, {}, true)
    assert(not trigger and guard == minion and #ids == 1 and ids[1] == minion.object_id)
end

-- 验证射击平台两端的停步误差都留在地面，并有机会射中巡逻到左侧的鼠。
-- 几何求交仅测试投射带；地形必须由原版另行确认，不能把鼠脚点当作攻击框。
local stance = {
    job = 310,
    level = 45,
    mp = 200,
    skills_complete = true,
    skills = {
        [3000002] = { level = 8 },
        [3001005] = { level = 20, resource = { mpCon = 16, damage = 130, bulletCount = 2 } },
    },
    attack_profile = { weapon_id = 1452022, family = "bow", action_set = 3, actions = actions.bow },
}
local inventory = {
    status = "ok",
    checksums_valid = true,
    equipped = { { slot = -11, item_id = 1452022 } },
    items = { { item_id = 2060000, quantity = 100 } },
}
local game = { character = stance, inventory = inventory }
assert(boss.shooter(game) == "bow")
inventory.items[1].quantity = 0
assert(not boss.shooter(game))
inventory.items[1].quantity = 1
assert(not boss.shooter(game))
inventory.items[1].quantity = 100
inventory.items[1].item_id = 2061000
assert(not boss.shooter(game))
inventory.items[1].item_id = 2060000
stance.skills[3000002].level = 7
assert(not boss.shooter(game))
stance.skills[3000002].level = 8
inventory.equipped[1].item_id = 1452012
assert(not boss.shooter(game))
inventory.equipped[1].item_id = 1452022
local shot = range.query(3001005, stance, inventory)
local function clear() return true end
local function check(level, id, x, y, left, right, ground)
    local target = mob(id, 1, x)
    target.y = y
    target.attack_rect = { left = x - 18, right = x + 18, top = y - 40, bottom = y }
    local _, point = boss.observe(level, { target }, 0, {})
    local scene = { monsters_complete = true, mobs = { target } }
    for _, offset in ipairs({ -6, 6 }) do
        stance.x, stance.y = point.x + offset, point.y
        assert(stance.x > left and stance.x < right and stance.y == ground)
        assert(range.evaluate(shot, stance, target, "right", nil, scene) == "unknown")
        assert(range.evaluate(shot, stance, target, "right", clear, scene) == "inside")
    end
end
local function platforms()
    check(7, 9300170, 189, -1037, -265, -183, -990)
    check(7, 9300169, 203, -1263, -265, -183, -1263)
    check(7, 9300171, 203, -1535, -265, -183, -1469)
    check(9, 9300006, 574, 0, 180, 262, 74)
end
platforms()
-- 从左墙看离地目标，唯一合适的射击点在机关孤台。加入边界后连缓存站位也应作废。
do
    local plan = require("lib.combat.positioning").plan
    local nav = { model = { stand_height = 70, wall_margin = 12 }, platforms = {} }
    for i, row in ipairs({ { -310, 1210, 184 }, { 554, 636, 0 } }) do
        local l, r, y = table.unpack(row)
        nav.platforms[i] = { index = i, left = l, right = r, segments = { l, r, y, y } }
    end
    stance.x, stance.y = -310, 184
    local target = mob(9300012, 9, 240)
    target.y, target.attack_rect = 50, { left = 180, right = 300, top = -65, bottom = 50 }
    local world = { character = stance, monsters_complete = true, mobs = { target } }
    local state, env = { params = { hunt = true } }, { now = 1, navigation = function() return nav end }
    state.stance = assert(plan(state, env, world, target, shot))
    assert(state.stance.y == 0)
    env.stance_top = require("lib.lpq.cards")[9].stance_top
    assert(not plan(state, env, world, target, shot))
    target.y, target.attack_rect.top, target.attack_rect.bottom = 184, 69, 184
    assert(plan(state, env, world, target, shot).y == 184)
end
stance.job = 410
stance.skills = {
    [4000001] = { level = 8 },
    [4001344] = { level = 20, resource = { mpCon = 16, damage = 150, bulletCount = 2 } },
}
stance.attack_profile = { weapon_id = 1472032, family = "swordOL", action_set = 7, actions = actions.swordOL }
inventory.equipped[1].item_id = 1472032
inventory.items[1].item_id = 2070007
assert(not boss.shooter(game)) -- 等级不够的飞镖
inventory.items[1].item_id = 2070000
assert(boss.shooter(game) == "ranged")
shot = range.query(4001344, stance, inventory)
platforms()

-- 同一张通行证在第七关是交付物，第九关是召唤物。真人队长不参与自动拾取分工。
local drops = {
    { item_id = 4001156, x = 228, y = -1037, landed = true },
    { item_id = 4001022, x = 599, y = 0, landed = true },
    { item_id = 4001023, x = 930, y = 184, landed = true },
}
local loot = require("lib.loot")
assert(loot.nearest(drops[1], drops, 4001022) == drops[2])
assert(loot.nearest(drops[2], drops, 4001023) == drops[3])
local players = { [1] = drops[3], [2] = { x = 920, y = 184 }, [3] = { x = 940, y = 184 } }
assert(boss.collector({ 3, 2 }, players, drops[3]) == 3)
players[3].y = 74
assert(boss.collector({ 3, 2 }, players, drops[3]) == 2)
print("时空裂缝：击鼠平台、远程投射带、首领与召唤小怪、收票分工通过")
