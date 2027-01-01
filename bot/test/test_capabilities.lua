local actions = dofile("bot/test/fixtures/weapon.lua")
-- V1 已学等级、负槽与药品/材料的代表值；下列空状态和动作空闲是显式的离线前提。
local capabilities = require("lib.combat.capabilities")
local function actor(job, weapon, id, level, row)
    local c = { job = job, hp = 1000, max_hp = 1000, mp = 500, skills_complete = true, buffs_status = "ok",
        buffs = {}, on_ground = true, on_rope = false, action_idle = true,
        skills = { [tostring(id)] = { level = level, resource = row } } }
    local bag = { status = "ok", checksums_valid = true, equipped = { { slot = -11, item_id = weapon } }, items = {} }
    local game = { character = c, inventory = bag }
    local catalog = { skills = { [id] = { [level] = { mpCon = row.mpCon } } } }
    return game, catalog, function(remaining) return capabilities.inspect(game, id, catalog, remaining) end
end

local game, catalog, inspect = actor(231, 1372016, 2301002, 30, { mpCon = 24, mobCount = 6 })
local c = game.character
local heal = inspect()
assert(heal.learned and heal.usable and heal.dispatchable and heal.mp == 24)
local restore, damage = table.unpack(heal.action.effects)
assert(capabilities.matches(restore, { kind = "self" }))
assert(capabilities.matches(restore, { kind = "party", present = true, revive_pose = false }))
assert(capabilities.matches(restore, { kind = "party", present = true }) == nil)
assert(capabilities.matches(restore, { kind = "party", present = true, revive_pose = true }) == false)
assert(capabilities.matches(damage, { kind = "monster", undead = false }) == false)
assert(capabilities.matches(damage, { kind = "monster" }) == nil)
assert(capabilities.matches(damage, { kind = "monster", undead = true }))
c.mp = 23
assert(inspect().reason == "mp_insufficient" and heal.usable)
c.mp, c.on_rope = 24, true
assert(inspect().usable and inspect().dispatch_reason == "posture_busy")
c.on_rope, c.action_idle = false, nil
assert(inspect().dispatch_reason == "posture_unknown")
c.action_idle, c.buffs = true, { { stat = "SEAL", disease = true } }
assert(inspect().dispatch_reason == "restricted")
c.buffs, c.buffs_status = {}, "unknown"
assert(inspect().reason == "buffs_unknown")
c.buffs_status = "ok"
catalog.skills[2301002][30].cooltime = 5
assert(inspect().dispatch_reason == "cooldown_unknown")
assert(inspect({ [2301002] = 2 }).dispatch_reason == "cooldown")
assert(inspect({ [2301002] = 0 }).dispatchable)
c.skills["2301002"].level = 15
assert(inspect().reason == "level_resource_unknown" and inspect().action.effects[1].geometry.max_x == 250)
catalog.skills[2301002][15] = { mpCon = 12 }
assert(inspect().reason == "resource_conflict")

local ice, ice_catalog, cast = actor(221, 1372016, 2001005, 20, { mad = 40, attackCount = 2, mpCon = 20 })
ice.character.skills_complete = false
assert(cast().reason == "passive_unknown")
ice.character.skills["2210001"] = { level = 1 }
ice_catalog.skills[2210001] = { { x = 105 } }
assert(cast().mp == 21 and cast().dispatchable)
ice.character.skills["2201002"] = { level = 20, resource = { range = 150, mpCon = 13 } }
ice_catalog.skills[2201002] = { [20] = { mpCon = 13 } }
assert(capabilities.inspect(ice, 2201002, ice_catalog).action.effects[1].geometry.distance == 150)
assert(capabilities.inspect(ice, 2201002, ice_catalog).dispatch_reason == "cooldown_unknown")
assert(capabilities.inspect(ice, 2201002, ice_catalog, { [2201002] = 0.1 }).dispatch_reason == "cooldown")
ice.character.skills["2201002"].resource.range = nil
assert(capabilities.inspect(ice, 2201002, ice_catalog, { [2201002] = 0 }).dispatch_reason == "distance_unknown")

local hero, _, slash = actor(111, 1402004, 1001005, 20, { damage = 130, hpCon = 16, mpCon = 14, mobCount = 6 })
hero.character.hp = 16
assert(slash().reason == "hp_insufficient")
hero.character.hp = 17
assert(slash().usable and slash().dispatch_reason == "skill_range_unverified")
hero.character.skills["1001005"].resource.hpCon = nil
assert(slash().reason == "hp_cost_unknown")
hero.inventory.equipped[1].item_id = 1452012
assert(slash().reason == "weapon_mismatch")

local dk, fire_catalog, fire = actor(131, 1432010, 1301007, 30, { mpCon = 60 })
fire_catalog.skills[1301007][30] = { x = 60, y = 60, time = 300, mpCon = 60 }
assert(fire().usable and #fire().action.effects == 2 and fire().action.effects[1].strength.value == 60)
assert(capabilities.matches(fire().action.effects[1], { kind = "party" }) == nil)

local bow, _, shot = actor(311, 1452012, 3001005, 20, { mpCon = 16, damage = 130, bulletCount = 2 })
bow.character.skills["3000002"] = { level = 8 }
assert(shot().reason == "ammo_insufficient")
bow.inventory.items = { { item_id = 2060000, quantity = 1 }, { item_id = 2060000, quantity = 1 } }
assert(shot().reason == "ammo_insufficient")
bow.inventory.items[1].quantity = 1000
assert(shot().usable and shot().action.effects[1].geometry.far_x == 420 and not shot().dispatchable)
bow.inventory.equipped[1].item_id = 1452051
bow.character.attack_profile = { weapon_id = 1452051, family = "bow", action_set = 3, actions = actions.bow }
bow.character.attack_profile.move_action = 2
assert(shot().dispatchable and shot().profile == 1452051)
bow.inventory.capacities = { ["4"] = 24 }
assert(shot().reason == "inventory_unknown")
bow.inventory.capacities = { ["2"] = 24 }
assert(shot().dispatchable)
bow.inventory.items[1].quantity = nil
assert(shot().reason == "inventory_unknown")
bow.inventory.items[1].quantity = 1000
bow.character.skills["3001005"].resource.bulletCount = nil
assert(shot().reason == "ammo_cost_unknown")
bow.inventory.checksums_valid = false
assert(shot().reason == "inventory_unknown")

local thief, thief_catalog, stars = actor(411, 1472031, 4001344, 20, { mpCon = 16, damage = 150, bulletCount = 2 })
assert(stars().reason == "ammo_insufficient")
thief.inventory.items = { { item_id = 2070004, quantity = 1000 } }
assert(stars().usable and stars().ammo.need == 2)
assert(capabilities.inspect(thief, 4111006, thief_catalog).reason == "not_learned")
thief.character.skills_complete = false
assert(capabilities.inspect(thief, 4111006, thief_catalog).reason == "skills_unknown")
thief.character.skills["4111002"] = { level = 30, resource = { mpCon = 55 } }
thief_catalog.skills[4111002] = { [30] = { itemCon = 4006001, itemConNo = 1, mpCon = 55 } }
thief.inventory.capacities = { ["2"] = 24 }
assert(capabilities.inspect(thief, 4111002, thief_catalog).reason == "inventory_unknown")
thief.inventory.capacities["4"] = 24
assert(capabilities.inspect(thief, 4111002, thief_catalog).reason == "material_insufficient")
thief.inventory.items[2] = { item_id = 4006001, quantity = 50 }
local shadow = capabilities.inspect(thief, 4111002, thief_catalog)
assert(shadow.material.available == 50 and shadow.reason == "insufficient_evidence" and not shadow.dispatchable)

local _, boost_catalog, boost = actor(411, 1472063, 4101003, 1, { mpCon = 29, hpCon = 29 })
boost_catalog.skills[4101003][1] = { mpCon = 29, hpCon = 29, x = -2, time = 10 }
assert(boost().reason == "weapon_unverified")
local _, guard_catalog, guard = actor(231, 1372016, 2001002, 1, { mpCon = 6 })
assert(guard().reason == "duration_unknown")
guard_catalog.skills[2001002][1].time = 111
assert(guard().reason == "buff_strength_unknown")
local _, sharp_catalog, sharp = actor(312, 1452012, 3121002, 30, { mpCon = 40 })
sharp_catalog.skills[3121002][30] = { mpCon = 40, time = 300, x = 15, y = 140 }
assert(sharp().action.effects[1].strength.value == 3980)
local arch, free_catalog, free = actor(212, 1372016, 2121004, 1, {})
free_catalog.skills[2121004][1] = { time = 11, cooltime = 600, x = 1 }
arch.character.skills["2110001"] = { level = 1 }
assert(free({ [2121004] = 0 }).mp == 0 and free().dispatch_reason == "cooldown_unknown")
for _, job in ipairs({ 111, 131, 221, 231, 311, 411 }) do
    local _, beginner_catalog, speed = actor(job, 0, 1002, 1, { mpCon = 10 })
    beginner_catalog.skills[1002][1] = { time = 4, speed = 10, mpCon = 10 }
    assert(speed().usable and speed().action.effects[1].stat == "SPEED")
end
local _, _, wrong = actor(231, 1372016, 2111002, 30, { mpCon = 50, mad = 120, mobCount = 6 })
assert(wrong().reason == "job_mismatch")
