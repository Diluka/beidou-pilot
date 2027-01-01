package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local actions = dofile("bot/test/fixtures/weapon.lua")

local skills = require("lib.combat.skills")

local thief = {x = 100, y = 100, hp = 200, max_hp = 200, mp = 60, job = 400, skills_complete = true,
    attack_profile = {family = "swordOL", weapon_id = 1472061, action_set = 7, move_action = 4,
        actions = actions.swordOL},
    skills = {
        ["4000001"] = {level = 8, resource = {range = 200}},
        ["4001344"] = {level = 16, name = "双飞斩", resource = {mpCon = 14, damage = 130, bulletCount = 2}},
    }}
local inventory = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1472061}},
    items = {{item_id = 2070015, quantity = 50}}}
local shot = assert(skills.choose(thief, inventory))
assert(shot.skill_id == 4001344 and shot.mp_cost == 14 and shot.effects[1].geometry.far_x == 400)
assert(select(2, skills.choose(thief, inventory, 4001334)) == "skill_not_learned")
inventory.items[1].quantity = 1
assert(select(2, skills.choose(thief, inventory)) == "projectile_ammo_unverified")
inventory.items[1].quantity, thief.mp = 50, 13
assert(select(2, skills.choose(thief, inventory, 4001344)) == "mp_insufficient")

local mage = {job = 200, mp = 30, skills_complete = true, skills = {
    [2001004] = {level = 1, resource = {mpCon = 6, mad = 20}},
    [2001005] = {level = 20, resource = {mpCon = 20, mad = 40, attackCount = 2}},
}}
local options = {}
assert(skills.choose(mage, nil, nil, options).skill_id == 2001005 and #options == 2)
local bolt = mage.skills[2001004]
bolt.resource.mad = 81
assert(skills.choose(mage).skill_id == 2001004)
bolt.resource.mad = 20
mage.skills[2001005].resource = nil
assert(select(2, skills.choose(mage, nil, 2001005)) == "skill_resource_unavailable")
mage.skills[2001005].resource = {mpCon = 20, mad = 40, attackCount = 2}
mage.mp = 6
assert(skills.choose(mage).skill_id == 2001004)
mage.skills = {}
assert(select(2, skills.choose(mage)) == "weapon_unknown")

local warrior = {job = 100, hp = 8, max_hp = 100, mp = 10, skills_complete = true,
    attack_profile = {family = "mace", weapon_id = 1322005, action_set = 1, actions = actions.mace}, skills = {
        [1001004] = {level = 1, resource = {mpCon = 4, damage = 108}},
        [1001005] = {level = 1, resource = {mpCon = 6, hpCon = 8, damage = 72, mobCount = 6}},
    }}
local weapon = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1322005}}}
assert(select(2, skills.loadout(warrior, weapon, {area_skill_id = 1001005})) == "hp_insufficient")
local single = assert(skills.loadout(warrior, weapon, {}))
assert(single.single and not single.area)
warrior.hp = 9
assert(not skills.choose(warrior, weapon, 1001005))
local pair = assert(skills.loadout(warrior, weapon, {skill_id = 1001004, area_skill_id = 1001005}))
assert(pair.single and pair.area and pair.area.mob_count == 6)
warrior.mp = 6
assert(skills.loadout(warrior, weapon, {}).area)
print("quick combat skill selection and resource checks passed")
