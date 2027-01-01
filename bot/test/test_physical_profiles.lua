package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local actions = dofile("bot/test/fixtures/weapon.lua")

local skills = require("lib.combat.skills")
local range = require("lib.hunt_range")

local function target(id, x, radius)
    return {object_id = id, active = true, x = x, y = 100, hp_percent = 100,
        attack_rect = {left = x - radius, right = x + radius, top = 40, bottom = 100}}
end

local cases = {
    {job = 111, weapon = 1402004, family = "swordTL", set = 5, skill = 1001004},
    {job = 131, weapon = 1432010, family = "spear", set = 2, skill = 1001004},
    {job = 311, weapon = 1452012, family = "bow", set = 3, skill = 3001005, ammo = 2060000},
    {job = 411, weapon = 1472031, family = "swordOL", set = 7, skill = 4001344, ammo = 2070015},
}

for _, case in ipairs(cases) do
    local character = {job = case.job, x = 0, y = 100, hp = 100, max_hp = 100, mp = 100,
        on_ground = true, action_idle = true, skills_complete = true,
        attack_profile = {weapon_id = case.weapon, family = case.family, action_set = case.set, move_action = 4,
            actions = actions[case.family]},
        skills = {[case.skill] = {level = 10, resource = {mpCon = 10, damage = 150}}}}
    local inventory = {status = "ok", checksums_valid = true,
        equipped = {{slot = -11, item_id = case.weapon}}, items = {}}
    if case.ammo then
        inventory.items[1] = {item_id = case.ammo, quantity = 2}
        character.skills[case.skill].resource.bulletCount = 2
    else
        character.skills[1001005] = {level = 10, resource = {damage = 100, mpCon = 6, hpCon = 8, mobCount = 6}}
    end
    local loadout = assert(skills.loadout(character, inventory, {}), case.job)
    assert(loadout.single.skill_id == case.skill)
    if case.ammo then
        inventory.items[1].quantity = 1
        assert(select(2, skills.loadout(character, inventory, {})) == "projectile_ammo_unverified")
        inventory.items[1].quantity = 2
    else
        assert(loadout.area.skill_id == 1001005)
        for _, shot in ipairs({loadout.single, loadout.area}) do
            assert(range.evaluate(shot, character, target(2, case.job == 111 and 52 or 60, 1), "right") == "variable")
            assert(range.evaluate(shot, character, target(3, case.job == 111 and 90 or 113, 1), "right") == "variable")
            assert(range.evaluate(shot, character, target(4, -70, 2), "left") == "inside")
        end
    end
    local profile = character.attack_profile
    character.attack_profile = nil
    assert(not skills.loadout(character, inventory, {}))
    character.attack_profile = profile
    for key, wrong in pairs({actions = {}, action_set = 1, weapon_id = 1322005}) do
        local saved = profile[key]
        profile[key] = wrong
        assert(not skills.loadout(character, inventory, {}), case.job .. ": " .. key)
        profile[key] = saved
    end
    if case.family == "swordTL" then
        -- 同组双手剑的攻击框长度不同，换装观察仍须与装备槽一致。
        local edge = target(5, 130, 1)
        assert(range.evaluate(loadout.single, character, edge, "right") == "variable")
        profile.family, profile.actions, profile.weapon_id = "swordTS", actions.swordTS, 1402000
        assert(not skills.loadout(character, inventory, {}))
        inventory.equipped[1].item_id = 1402000
        local short = assert(skills.loadout(character, inventory, {}))
        assert(range.evaluate(short.single, character, edge, "right") == "outside")
    end
    inventory.checksums_valid = false
    assert(not skills.loadout(character, inventory, {}))
end
print("physical profiles, range and projectile checks passed")
