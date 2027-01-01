local actions = dofile("bot/test/fixtures/weapon.lua")
local skills = require("lib.combat.skills")
local capabilities = require("lib.combat.capabilities")
local range = require("lib.hunt_range")

local gun = {weapon_id = 1492000, family = "gun", action_set = 9, actions = actions.gun}
local club = {weapon_id = 1322005, family = "mace", action_set = 1, actions = actions.mace}
local c = {job = 500, level = 10, x = 0, y = 0, hp = 100, max_hp = 100, mp = 4,
    on_ground = true, on_rope = false, action_idle = true, buffs_status = "ok", buffs = {},
    skills = {}, skills_complete = true, attack_profile = club}
local inv = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1322005}}, items = {}}
local manual = {skill_id = 5001003}

-- 普攻不受职业或是否已转职限制。手选技能不替招。
local start = assert(skills.loadout(c, inv, {}))
assert(start.single.action == "attack" and skills.choose(c, inv).action == "attack")
assert(select(2, skills.loadout(c, inv, manual)) == "skill_not_learned")
c.skills[5001002] = {level = 1, resource = {damage = 100}}
assert(skills.loadout(c, inv, {}).single.action == "attack")
c.skills[5001002] = nil
local row = {damage = 61, mpCon = 4, bulletCount = 2, range = 215}
c.skills["5001003"] = {level = 1, resource = row}
local options = {}
local transition = assert(skills.loadout(c, inv, {}, options))
assert(transition.single.weapon_id == 1322005 and not transition.single.skill_id)
assert(options[1].unavailable_reason == "weapon_mismatch" and skills.choose(c, inv).action == "attack")
assert(select(2, skills.loadout(c, inv, manual)) == "weapon_mismatch")
c.skills = {}
for _, job in ipairs({0, 100, 200, 300, 400, 500, 520, 1500}) do
    c.job = job
    assert(skills.loadout(c, inv, {}).single.action == "attack")
    assert(skills.choose(c, inv).action == "attack")
end
c.job, c.skills_complete = 500, false
assert(select(2, skills.loadout(c, inv, {})) == "skills_unavailable")
c.skills_complete = true
c.attack_profile = {weapon_id = 1402004, family = "swordTL", action_set = 5, actions = actions.swordTL}
inv.equipped[1].item_id = 1402004
assert(skills.loadout(c, inv, {}).single.action == "attack")
inv.equipped[1].item_id = 1332007
c.attack_profile = {weapon_id = 1332007, family = "swordOS", action_set = 1, actions = actions.swordOS}
c.job, c.skills = 400, { [4001002] = {level = 1, resource = {mpCon = 5}} }
local dagger = assert(skills.choose(c, inv))
assert(dagger.action == "attack" and range.overlaps(dagger, c, {left=40, right=50, top=-24, bottom=-19}, "right"))
assert(not range.overlaps(dagger, c, {left=2, right=5, top=-24, bottom=-19}, "right"))

-- 无攻击技能的远程武器使用一发普攻，弹道查询传 0，不占用主动技能。
for _, case in ipairs({{300,1452051,"bow",3,2060000,300}, {300,1462000,"crossBow",4,2061000,300},
    {400,1472061,"swordOL",7,2070000,200}, {500,1492000,"gun",9,2330000,200}}) do
    local job, id, family, group, ammo, far = table.unpack(case)
    inv.equipped[1].item_id, inv.items = id, {{item_id = ammo, quantity = 1}}
    c.job, c.skills, c.attack_profile = job, {}, {weapon_id = id, family = family, action_set = group,
        actions = actions[family]}
    local normal = assert(skills.loadout(c, inv, {})).single
    local mob = {object_id = 7, attack_rect = {left=128, right=145, top=-36, bottom=0}}
    assert(normal.action == "attack" and normal.mp_cost == 0 and not normal.skill_id)
    assert(range.evaluate(normal, c, mob, "right", function(skill, object, facing, distance)
        return skill == 0 and object == 7 and facing == "right" and distance == far
    end, {monsters_complete=true, mobs={mob}}) == "inside")
    inv.items = {}
    assert(select(2, skills.choose(c, inv)) == "projectile_ammo_unverified")
end
-- 被排除的技能不能掩盖普攻缺弹，否则已授权的补给无法接手。
c.skills = {[5001002] = {level = 1, resource = {damage = 100}}}
assert(select(2, skills.loadout(c, inv, {})) == "projectile_ammo_unverified")
c.skills = { ["5001003"] = {level = 1, resource = row} }

-- 换装必须等现场形象吻合。子弹单槽至少两发，不能拼槽，也不能用飞镖或超等级弹药。
inv.equipped[1].item_id, c.attack_profile = 1492000, club
assert(not skills.loadout(c, inv, {}))
c.attack_profile = gun
for _, job in ipairs({400, 510, 521, 522}) do
    c.job = job
    assert(select(2, skills.loadout(c, inv, manual)) == "job_mismatch")
end
c.job = 500
local catalog = {skills = {[5001003] = {[1] = {mpCon = 4}}}}
local function inspect()
    return capabilities.inspect({character = c, inventory = inv}, 5001003, catalog)
end
inv.items = {{item_id = 2330000, quantity = 1}, {item_id = 2330000, quantity = 1},
    {item_id = 2070000, quantity = 100}, {item_id = 2330001, quantity = 100}, {item_id = 2331000, quantity = 100}}
assert(select(2, skills.loadout(c, inv, {})) == "projectile_ammo_unverified")
assert(select(2, skills.loadout(c, inv, manual)) == "projectile_ammo_unverified")
assert(inspect().reason == "ammo_insufficient")
inv.items[1].quantity = 2
local cap = inspect()
assert(cap.dispatchable and cap.profile == 1492000 and cap.ammo.need == 2 and cap.ammo.available == 2)
assert(cap.action.count.limit == 1 and cap.action.effects[1].hit_count == 2)
local shot = assert(skills.loadout(c, inv, {})).single
assert(shot.action == "skill" and shot.skill_id == 5001003 and shot.power == 122 and shot.mob_count == 1)
assert(shot.mp_cost == 4 and skills.choose(c, inv).skill_id == 5001003)
assert(select(2, skills.loadout(c, inv, {area_skill_id = 5001003})) == "skill_kind_mismatch")
c.mp = 3
assert(select(2, skills.loadout(c, inv, {})) == "mp_insufficient")
c.mp, row.range = 4, nil
assert(select(2, skills.loadout(c, inv, {})) == "skill_resource_unavailable")
row.range = 350
assert(select(2, skills.loadout(c, inv, {})) == "skill_resource_unavailable")
row.range, row.bulletCount = 215, nil
assert(select(2, skills.loadout(c, inv, {})) == "skill_resource_unavailable")
row.bulletCount = 1
assert(inspect().reason == "ammo_cost_unknown" and not skills.loadout(c, inv, {}))
row.bulletCount = 2
gun.action_set = 7
assert(not skills.loadout(c, inv, {}) and not inspect().dispatchable)
gun.action_set = 9

-- 同高时可打到 200 以外，近端分带相位不一致不可保证命中，近身有怪时可能挥枪。
local target = {object_id = 8, attack_rect = {left = 210, right = 215, top = -40, bottom = 0}}
local scene = {monsters_complete = true, mobs = {target}}
local function ray(id, object, direction, far)
    assert(id == 5001003 and object == 8 and direction == "right" and far == 215)
    return true
end
assert(range.evaluate(shot, c, target, "right", ray, scene) == "inside")
assert(range.evaluate(shot, c, target, "right", function() return false end, scene) == "blocked")
assert(range.evaluate(shot, c, target, "right", nil, scene) == "unknown")
scene.mobs[2] = {object_id = 9, attack_rect = {left = 18, right = 22, top = -20, bottom = 0}}
assert(select(2, range.evaluate(shot, c, target, "right", ray, scene)) == "projectile_melee_fallback_possible")
scene.mobs[2] = nil
target.attack_rect = {left = 62, right = 64, top = -35, bottom = -25}
assert(select(2, range.evaluate(shot, c, target, "right", ray, scene)) == "projectile_scan_varies")
target.attack_rect = {left = -350, right = -330, top = -40, bottom = 0}
assert(range.evaluate(shot, c, target, "left", nil, scene) == "outside")
c.job, c.level, c.mp = 520, 70, 7
inv.items = {{item_id = 2331000, quantity = 2}, {item_id = 2332000, quantity = 2}}
assert(select(2, skills.loadout(c, inv, manual)) == "projectile_ammo_unverified")
assert(inspect().reason == "ammo_insufficient")
inv.items[1].item_id = 2330003
c.skills["5001003"] = {level = 20, resource = {mpCon = 7, damage = 80, bulletCount = 2, range = 350}}
local trained = assert(skills.loadout(c, inv, manual)).single
assert(trained.power == 160 and trained.mp_cost == 7 and range.overlaps(trained, c, target.attack_rect, "left"))
c.skills["5210000"] = {level = 1}
assert(not skills.loadout(c, inv, manual))
