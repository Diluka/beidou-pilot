local actions = dofile("bot/test/fixtures/weapon.lua")
local skills = require("lib.combat.skills")
local range = require("lib.hunt_range")
local space = require("lib.combat.space")
local function target(id, x, y)
    return {object_id = id, active = true, x = x, y = y or 0,
        attack_rect = {left = x, right = x + 1, top = (y or 0) - 1, bottom = y or 0}}
end

-- 冰雷二转只能用已学的本系攻击；三转同时有两项范围技时，看当拍资源。
local thunder = {mpCon = 40, mad = 60, mobCount = 6, lt = {x = -170, y = -70}, rb = {x = 170, y = 70}}
local ice = {mpCon = 50, mad = 90, mobCount = 6, lt = {x = -200, y = -150}, rb = {x = 200, y = 150}}
local c = {job = 220, level = 80, x = 0, y = 0, mp = 50, hp = 100, max_hp = 100, magic_origin_is_caster = true,
    skills_complete = true, skills = { [2201004] = {level = 30, resource = {mpCon = 24, mad = 100}},
        [2001005] = {level = 20, resource = {mpCon = 20, mad = 40, attackCount = 2}},
        [2201005] = {level = 30, resource = thunder}, [2211002] = {level = 30, resource = ice} }}
local shot = assert(skills.loadout(c, nil, {}))
assert(shot.single.skill_id == 2201004 and shot.area.skill_id == 2201005)
assert(select(2, skills.loadout(c, nil, {area_skill_id = 2211002})) == "job_mismatch")
assert(range.evaluate(shot.single, c, target(1, 50, -28), "right", function() error("ice has no ray") end) == "inside")
assert(range.evaluate(shot.single, c, target(1, 300, -28), "right") == "outside")
assert(range.evaluate(shot.area, c, target(1, -170, 70), "right") == "inside")
assert(range.evaluate(shot.area, c, target(1, -170, 71), "left") == "outside")
c.job = 221
assert(skills.loadout(c, nil, {}).area.skill_id == 2211002)
c.mp = 40
assert(skills.loadout(c, nil, {}).area.skill_id == 2201005)
local fixed = {area_skill_id = 2201005}
assert(not skills.loadout(c, nil, fixed).single)
thunder.lt = nil
assert(select(2, skills.loadout(c, nil, fixed)) == "skill_resource_unavailable")
thunder.lt = {x = -170, y = -70}
c.skills[2210001] = {level = 1, resource = {x = 105}}
local menu = {}
assert(select(2, skills.loadout(c, nil, fixed, menu)) == "mp_insufficient")
for _, item in ipairs(menu) do
    if item.id == 2201005 then assert(item.kind == "area" and item.unavailable_reason == "mp_insufficient") end
end
local preview = range.query(2201005, c)
assert(preview.mp_cost == 42 and preview.skill_id == 2201005, "缺蓝不改变查询的技能")
c.buffs_status, c.buffs = "ok", {{stat = "INFINITY"}}
assert(skills.loadout(c, nil, fixed).area.mp_cost == 0)
c.buffs_status, c.buffs = nil, nil
c.job, c.mp = 231, 60
c.skills[2301005] = {level = 11, resource = {mpCon = 12, mad = 42}}
local holy = assert(skills.choose(c, nil, 2301005))
local mob = target(9, -100, -28)
assert(range.evaluate(holy, c, mob, "left") == "unknown")
assert(range.evaluate(holy, c, mob, "left", function(id, object, side, far)
    assert(id == 2301005 and object == 9 and side == "left" and not far)
    return false
end) == "blocked")
assert(range.evaluate(holy, c, mob, "left", function() return true end) == "inside")
assert(select(2, skills.choose(c, nil, 2201004)) == "job_mismatch")

-- 枪用向左的等级框，普通武器动作未知不影响该技能，不能把左右两侧目标相加。
local slot = {slot = -11, item_id = 1432010}
local inv = {status = "ok", checksums_valid = true, equipped = {slot}, items = {}}
c.job, c.magic_origin_is_caster = 131, nil
for i, cap in ipairs({1, 2, 3, 1, 2, 3}) do
    local level = i * 5
    local reach, top = 130 + (level - 1) // 10 * 10, -50 - (level - 1) // 10 * 10
    c.skills = {[1311001] = {level = level, resource = {mpCon = 24, damage = 170, mobCount = cap,
        attackCount = level > 15 and 3 or 2, lt = {x = -reach, y = top}, rb = {x = -16, y = 0}}}}
    menu = {}
    local loadout = assert(skills.loadout(c, inv, {}, menu))
    local kind = cap == 1 and "single" or "area"
    local lance = assert(loadout[kind])
    assert(menu[1].kind == kind and lance.mob_count == cap)
    assert(range.evaluate(lance, c, target(1, 16), "right") == "inside")
    assert(range.evaluate(lance, c, target(1, 15), "right") == "outside")
    assert(range.evaluate(lance, c, target(1, -reach, top + 1), "left") == "inside")
    assert(range.evaluate(lance, c, target(1, -reach, top), "left") == "outside")
    assert(range.evaluate(lance, c, target(1, reach), "right") == "outside")
    assert(select(2, space.coverage(lance, {target(1, 40), target(2, -40)}, c, "right")) == 1)
end
slot.item_id = 1442000
assert(select(2, skills.loadout(c, inv, {})) == "weapon_mismatch")

-- 箭扫射仍是单体。不能跨槽凑四支或拿弩代替弓。
c.job, slot.item_id = 311, 1452012
c.attack_profile = {weapon_id = slot.item_id, family = "bow", action_set = 3, move_action = 4, actions = actions.bow}
c.skills = {[3111006] = {level = 30, resource = {mpCon = 32, damage = 100, bulletCount = 4}},
    [3000002] = {level = 8, resource = {range = 120}}}
inv.items = {{item_id = 2060000, quantity = 3}, {item_id = 2060000, quantity = 1}}
assert(select(2, skills.loadout(c, inv, {})) == "projectile_ammo_unverified")
inv.items[1].quantity = 4
local bow = assert(skills.loadout(c, inv, {})).single
assert(bow.mob_count == 1 and bow.power == 400)
mob = target(9, 410, -28)
local scene = {mobs = {mob}, monsters_complete = true}
assert(range.evaluate(bow, c, mob, "right", function(id, object, side, far)
    return id == 3111006 and object == 9 and side == "right" and far == 420
end, scene) == "inside")
assert(range.evaluate(bow, c, mob, "right", function() return false end, scene) == "blocked")
slot.item_id = 1462003
assert(select(2, skills.loadout(c, inv, {})) == "weapon_mismatch")

-- 查询未核实技能时仍能读取资源；提示和召唤动作都不构成角色出手许可。
c.mp, c.skills = 0, {[5211004] = {level = 5, range_hints = {lt = {x = -30, y = -30}, rb = {x = 30, y = 30}}},
    [5220002] = {level = 1, summon_attacks = {attack1 = {r = 150}, attack2 = {r = 200}}}}
local raw = range.query(5211004, c)
assert(raw.raw.lt.x == -30 and raw.status == "unknown" and #raw.effects == 0)
assert(range.query(5220002, c).raw.summon_attacks.attack2.r == 200)
