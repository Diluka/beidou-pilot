package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local actions = dofile("bot/test/fixtures/weapon.lua")

local jump = require("lib.combat.jump_throw")
local skills = require("lib.combat.skills")

local function mob(id, x, y)
    return {object_id = id, x = x, y = y, active = true, can_fly = false,
        attack_rect = {left = x - 18, right = x + 18, top = y - 45, bottom = y}}
end

local function scene()
    local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
    nav.platforms = {{index = 1, left = 0, right = 300, segments = {0, 300, 100, 100}, open_left = false, open_right = false}}
    nav.walls, nav.ropes = {}, {}
    for kind in pairs(nav.candidates) do nav.candidates[kind] = {} end
    local c = {id = 1, x = 130, y = 100, on_ground = true, on_rope = false, action_idle = true,
        physics = {velocity = {x = 0, y = 0}}, movement = {max_jump_height = 77.00625}, job = 400,
        mp = 70, hp = 100, max_hp = 100, skills_complete = true,
        attack_profile = {family = "swordOL", weapon_id = 1472061, action_set = 7, move_action = 4,
            actions = actions.swordOL},
        skills = {[4001344] = {level = 10, resource = {mpCon = 11, damage = 100, bulletCount = 2}}}}
    local inventory = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1472061}},
        items = {{item_id = 2070015, quantity = 40}}}
    local target = mob(7, 199, 100)
    return nav, c, target, assert(skills.choose(c, inventory, 4001344)),
        {ready = true, map_id = 9, scene_generation = 3, character = c, inventory_info = inventory,
            monsters_complete = true, mobs = {target}}
end

local nav, actor, target, shot, world = scene()
local rays = 0
local function clear(skill_id, object_id, facing, far)
    assert(skill_id == 4001344 and object_id == target.object_id and facing == "right" and far > 0)
    rays = rays + 1
    return true
end
local launch = assert(jump.can_start(nav, actor, target, shot, world, "right", clear))
assert(launch.platform == 1 and launch.target_id == target.object_id and launch.far_x > 0 and rays == 1)
assert(select(2, jump.window(actor, target, launch, world, "right")) == "waiting_rise")
actor.on_ground, actor.y, actor.physics.velocity.y, actor.attack_profile = false, 87, -400, nil
assert(select(2, jump.window(actor, target, launch, world, "right")) == "waiting_rise")
actor.y = 80
assert(select(2, jump.window(actor, target, launch, world, "right")) == "waiting_rise")
actor.y = 69
assert(jump.window(actor, target, launch, world, "right") and rays == 1)
local near = mob(7, 164, 100)
near.attack_rect.left = 139
assert(select(2, jump.window(actor, near, launch, world, "right")) == "jump_too_close")
assert(not jump.window(actor, target, launch, world, "left"))
world.mobs[2] = mob(8, 260, 80)
assert(not jump.window(actor, target, launch, world, "right"))
world.mobs[2], actor.hp = nil, 90
assert(not jump.window(actor, target, launch, world, "right"))
actor.hp, actor.on_rope = 100, true
assert(not jump.window(actor, target, launch, world, "right"))
actor.on_rope, actor.physics.velocity.y = false, 10
assert(not jump.window(actor, target, launch, world, "right"))
actor.physics.velocity.y, actor.y = -90, 35
assert(not jump.window(actor, target, launch, world, "right"))
actor.y, world.scene_generation = 69, 4
assert(not jump.window(actor, target, launch, world, "right") and rays == 1)

-- 同一已核实动作组的另一把拳套也能请求跳镖，起跳后仍需核实当前主手与可用的一槽飞镖。
nav, actor, target, shot, world = scene()
local inv = world.inventory_info
actor.attack_profile.weapon_id, inv.equipped[1].item_id = 1472032, 1472032
assert(not jump.can_start(nav, actor, target, shot, world, "right", clear))
shot = assert(skills.choose(actor, inv, 4001344))
actor.attack_profile.action_set = 5
assert(not jump.can_start(nav, actor, target, shot, world, "right", clear))
actor.attack_profile.action_set = 7
assert(not jump.can_start(nav, actor, target, shot, world, "right", function() return false end))
launch = assert(jump.can_start(nav, actor, target, shot, world, "right", clear))
launch.start, launch.id = 1, 4
actor.on_ground, actor.y, actor.physics.velocity.y, actor.attack_profile = false, 69, -100, nil
local move = {jump_id = 4, phase = "jump_throw", target_id = 7}
local env = {now = 1.12, facing = function() return "right" end}
local function resume() return jump.resume(launch, world, move, target, env) end
assert(resume() == "attack")
inv.equipped[1].item_id = 1472061
assert(not resume())
inv.equipped[1].item_id, inv.items[1].quantity = 1472032, 1
inv.items[2] = {item_id = 2070000, quantity = 1}
assert(not resume())
actor.level, inv.items[2] = 40, {item_id = 2070016, quantity = 10}
assert(not resume())
actor.level = 50
assert(resume() == "attack")
launch.sent = true
assert(resume() == "released")
print("jump throw geometry and rising window passed")
