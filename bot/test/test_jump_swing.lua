package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local actions = dofile("bot/test/fixtures/weapon.lua")

local tactics = require("lib.combat.tactics")
local skills = require("lib.combat.skills")
local jump = assert(tactics({}, 110))
assert(jump.skill_id == 0 and not tactics({}, 210) and tactics({}, 410).skill_id == 4001344)

local function mob(id, x, y)
    return {
        object_id = id,
        x = x,
        y = y,
        active = true,
        attack_rect = { left = x - 18, right = x + 18, top = y - 45, bottom = y },
    }
end

local function floor(l, r, y) return { left = l, right = r, segments = { l, r, y, y } } end

local function scene()
    local nav = { model = { stand_height = 70 }, walls = {}, platforms = { floor(0, 300, 200), floor(135, 270, 100) } }
    local c = {
        x = 100,
        y = 200,
        job = 110,
        hp = 800,
        mp = 100,
        on_ground = true,
        on_rope = false,
        action_idle = true,
        physics = { velocity = { x = 0, y = 0 } },
        movement = { max_speed = 125, max_jump_height = 77 },
        attack_profile = { weapon_id = 1402004, action_set = 5, family = "swordTL", actions = actions.swordTL },
        skills_complete = true,
        skills = { ["1001004"] = { level = 1, resource = { damage = 108, mpCon = 4 } } },
    }
    local inv = { status = "ok", checksums_valid = true, equipped = { { slot = -11, item_id = 1402004 } } }
    local target = mob(7, 170, 100)
    local world = {
        ready = true,
        character = c,
        map_id = 9,
        scene_generation = 4,
        inventory_info = inv,
        mobs = { target },
        monsters_complete = true,
    }
    return nav, c, target, assert(skills.choose(c, inv, 1001004)), world
end

local nav, c, target, skill, world = scene()
local launch = assert(jump.can_start(nav, c, target, skill, world, "right"))
assert(not launch.run and launch.platform == 1 and launch.shot.action == "attack" and not launch.shot.skill_id)
assert(launch.shot.weapon_id == 1402004 and launch.far_x > 0 and skill.skill_id == 1001004)
launch.id, launch.start = 5, 2
local move = { jump_id = 5, phase = "jump_throw", target_id = 7 }
local env = { now = 2.1, facing = function() return "right" end }
local function resume() return jump.resume(launch, world, move, target, env) end
assert(resume() == "waiting_rise")
-- 已离地但只有部分挥击框能打到时继续等；不能把冲量或预估坐标当作实际窗口。
c.on_ground, c.y, c.physics.velocity.y, c.attack_profile = false, 180, -400, nil
assert(resume() == "waiting_rise")
c.y = 127
assert(resume() == "attack")
c.physics.on_ground = true
assert(not resume())
c.physics.on_ground = false
launch.sent = true
assert(resume() == "released")
launch.sent = nil
world.mobs[2] = mob(8, 164, 100)
assert(resume() ~= "attack")
world.mobs[2], c.hp = nil, 798
assert(not resume())
c.hp, move.jump_id = 800, 4
assert(not resume())
move.jump_id, world.scene_generation = 5, 5
assert(not resume())
world.scene_generation, world.inventory_info.equipped[1].item_id = 4, 1402003
assert(not resume())
world.inventory_info.equipped[1].item_id, c.physics.velocity.y = 1402004, 120
assert(not resume())
c.physics.velocity.y, env.now = -120, 2.4
assert(not resume())

-- 地面可打、头顶有台、落脚处不完整或拿不到当前动作资料时都不允许起跳。
nav, c, target, skill, world = scene()
local function start() return jump.can_start(nav, c, target, skill, world, "right") end
nav.platforms[2] = floor(135, 270, 180)
target = mob(7, 170, 180)
world.mobs[1] = target
assert(not start())
nav, c, target, skill, world = scene()
nav.platforms[3] = floor(85, 110, 151)
assert(select(2, start()) == "jump_ceiling")
nav.platforms[3], nav.walls = nil, { 129, 90, 200 }
assert(select(2, start()) == "jump_wall")
nav.walls, nav.platforms[1] = {}, floor(90, 300, 200)
assert(select(2, start()) == "jump_edge")
nav.platforms[1], c.attack_profile = floor(0, 300, 200), nil
world.inventory_info.equipped[1].item_id = 1302020
assert(not start())

-- 水平距离需要助跑补足；落点、沿途净空、起跳朝向都要通过，空中仍用本人本拍坐标。
nav, c, target, skill, world = scene()
target = mob(7, 210, 100)
world.mobs[1] = target
assert(not start())
c.physics.velocity.x = 125
launch = assert(start())
assert(launch.run and select(3, jump.grounded(nav, c, target, world, "right")))
nav.platforms[1] = floor(0, 162, 200)
assert(select(2, start()) == "jump_edge")
nav.platforms[1], nav.platforms[3] = floor(0, 300, 200), floor(152, 162, 140)
assert(select(2, start()) == "jump_ceiling")
nav.platforms[3], c.physics.velocity.x = nil, -125
assert(not start())
c.physics.velocity.x = 70
assert(not start())
c.physics.velocity.x, c.physics.velocity.y, c.on_ground, c.y = 125, -80, false, 127
assert(not jump.window(c, target, launch, world, "right"))
c.x = 128
assert(jump.window(c, target, launch, world, "right"))
assert(not jump.window(c, target, launch, world, "left"))

-- 左向镜像时，落地走廊应向左而非向右延伸。
nav, c, target, skill, world = scene()
c.x, c.physics.velocity.x = 200, -125
target = mob(9, 90, 100)
world.mobs[1], nav.platforms[2] = target, floor(30, 165, 100)
launch = assert(jump.can_start(nav, c, target, skill, world, "left"))
assert(launch.run and launch.direction == "left")
nav.platforms[1] = floor(138, 300, 200)
assert(not jump.can_start(nav, c, target, skill, world, "left"))
print("jump swing: verified normal attack, takeoff, clearance, running jump and interruption passed")
