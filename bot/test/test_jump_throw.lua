package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local jump = require("lib.combat.jump_throw")
local skills = require("lib.combat.skills")
local movement = require("lib.movement.executor")
local protocol = require("lib.agent.protocol")
local directive = require("lib.agent.hunt_order").TOPIC
local function mob(id, x, y)
    return {object_id = id, x = x, y = y, active = true, can_fly = false,
        attack_rect = {left = x - 18, right = x + 18, top = y - 45, bottom = y}}
end

local function scene()
    local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
    nav.platforms = {{index = 1, left = 0, right = 300, segments = {0,300,100,100}, open_left = false, open_right = false}}
    nav.walls, nav.ropes = {}, {}
    for kind in pairs(nav.candidates) do nav.candidates[kind] = {} end
    local c = {id = 1, x = 130, y = 100, on_ground = true, on_rope = false, action_idle = true,
        physics = {velocity = {x = 0, y = 0}}, movement = {max_jump_height = 77.00625},
        job = 400, mp = 70, hp = 100, max_hp = 100, skills_complete = true,
        attack_profile = {family = "swordOL", weapon_id = 1472061, action_set = 7, move_action = 4},
        skills = {[4001344] = {level=10, resource={mpCon=11, damage=100, bulletCount=2}}, [4000001]={level=8}}}
    local inv = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1472061}},
        items = {{item_id = 2070015, quantity = 40}}}
    local t = mob(7, 199, 100)
    local w = {ready = true, map_id = 9, scene_generation = 3, character = c, monsters_complete = true,
        inventory_info = inv, mobs = {t}}
    return nav, c, t, assert(skills.choose(c, inv, 4001344)), w
end

-- 目标原始受击框须覆盖真实投射带。地面发起时只查一次指定目标射线，空中不伪造站立姿态。
local n, c, t, shot, w = scene()
local rays = 0
local function clear(sid, id, facing, far)
    assert(sid == 4001344 and id == t.object_id and facing == "right" and far == 400)
    rays = rays + 1
    return true
end
local launch = assert(jump.can_start(n, c, t, shot, w, "right", clear))
assert(launch.platform == 1 and launch.target_id == t.object_id and launch.far_x == 400 and rays == 1)
assert(select(2, jump.window(c, t, launch, w, "right")) == "waiting_rise")
c.on_ground, c.y, c.physics.velocity.y, c.attack_profile = false, 87, -400, nil
assert(select(2, jump.window(c, t, launch, w, "right")) == "waiting_rise")
c.y = 80
assert(select(2, jump.window(c, t, launch, w, "right")) == "waiting_rise", "still in swing rectangle")
c.y = 69
assert(jump.window(c, t, launch, w, "right") and rays == 1)
local near = mob(7, 164, 100)
near.attack_rect.left = 139
assert(select(2, jump.window(c, near, launch, w, "right")) == "jump_too_close")
assert(not jump.window(c, t, launch, w, "left"))
assert(not jump.window(c, nil, launch, w, "right"))
w.mobs[2] = mob(8, 260, 80)
assert(not jump.window(c, t, launch, w, "right"))
w.mobs[2], c.hp = nil, 90
assert(not jump.window(c, t, launch, w, "right"))
c.hp, c.on_rope = 100, true
assert(not jump.window(c, t, launch, w, "right"))
c.on_rope, c.physics.velocity.y = false, 10
assert(not jump.window(c, t, launch, w, "right"))
c.physics.velocity.y, c.y = -90, 35
assert(not jump.window(c, t, launch, w, "right"))
c.y, w.scene_generation = 69, 4
assert(not jump.window(c, t, launch, w, "right") and rays == 1)

for _, change in ipairs({
    function(_, actor) actor.physics.velocity.x = -15 end,
    function(_, actor) actor.on_ground = false end,
    function(_, actor) actor.on_rope = true end,
    function(_, actor) actor.action_idle = false end,
    function(_, actor) actor.attack_profile.action_set = 3 end,
    function(_, _, target) target.x = 149 end,
    function(_, _, target) target.x = 211 end,
    function(_, _, target) target.y = 65 end,
    function(_, _, target) target.can_fly = true end,
    function(_, _, target) target.attack_rect.top = 80 end,
    function(_, _, target) target.attack_rect.right = 193 end,
    function(_, _, _, attack) attack.weapon_id = 1452051 end,
    function(_, _, _, attack) attack.skill_id = 3001005 end,
    function(_, _, _, _, world) world.monsters_complete = false end,
    function(_, _, _, _, world) world.mobs[2] = mob(8, 280, 100) end,
    function(_, _, _, _, world) world.mobs[2] = mob(8, 155, 100) end,
    function(_, _, _, _, world) world.mobs[1] = nil end,
    function(nav) nav.platforms[1].left = 117 end,
    function(nav) nav.walls = {160, -50, 55} end,
    function(nav) nav.platforms[2] = {index=2, left=20, right=200, segments={20,200,45,45}} end,
}) do
    n, c, t, shot, w = scene()
    change(n, c, t, shot, w)
    assert(not jump.can_start(n, c, t, shot, w, "right", clear))
end
assert(rays == 1)
n, c, t, shot, w = scene()
assert(not jump.can_start(n, c, t, shot, w, "right", function() return false end))
assert(not jump.can_start(n, c, t, shot, w, "right", function() return nil end))
assert(not jump.can_start(n, c, t, shot, w, "left", clear))
w.mobs[1] = mob(7, 61, 100)
c.attack_profile.move_action = 2 -- 已经停稳时按实际速度判断，不等动画切回站姿。
assert(jump.can_start(n, c, w.mobs[1], shot, w, "left", function() return true end))

local function setup()
    local nav, actor, target, skill, world = scene()
    local task = {executor="movement", task_id="m", goal_id="g", request_id="r", map_id=9,
        scene_generation=3, hunt=true, directive_topic=directive, hp_floor=0.3}
    local order = {version=1, phase="fight", map_id=9, scene_generation=3, goal_id="g", request_id="r",
        combat_id="c", movement_id="m", mode="area_continuous", platform=1,
        region_left=0, region_right=300, region_top=0, region_bottom=200}
    local request = {executor="combat", task_id="c", goal_id="g", request_id="r", map_id=9,
        scene_generation=3, hunt_version=1, phase="jump_throw", target_id=target.object_id, skill_id=skill.skill_id,
        jump_id=1, jump_x=actor.x, jump_y=actor.y, jump_direction="right", jump_hp=actor.hp, jump_far_x=400}
    local e = {now=0, player={}, jumps=0, task=task, order=order, request=request, c=actor, w=world}
    local state = {}
    function e.scene() return {terrain={status="available", navigation=nav}} end
    function e.observe() return world end
    function e.facing() return "right" end
    function e.read(topic)
        if topic == protocol.task_topic("movement") then return {value=e.task} end
        if topic == protocol.control_topic("movement") then return {value=e.control} end
        if topic == directive then return {value=e.order} end
        if topic == protocol.state_topic("combat") then return {value=e.request} end
    end
    function e.publish(topic, value)
        assert(protocol.flat(value))
        if topic == protocol.state_topic("movement") then e.report = value end
    end
    function e.player.move(dir) assert(dir == nil) end
    function e.player.stop(scope) assert(scope == "owned"); e.held = false end
    function e.player.jump(v)
        if v == false then e.held = false; return true end
        assert(not e.held)
        e.jumps = e.jumps + 1
        e.held = not e.reject
        return e.held
    end
    function e.step(now)
        e.now, e.report = now, nil
        assert(movement.step(state, e))
        return e.report
    end
    return e
end

local e = setup()
local report = e.step(0)
assert(report.phase == "jump_throw" and report.jump_id == 1 and report.target_id == 7 and not report.can_redirect)
assert(e.held and e.jumps == 1)
e.c.on_ground, e.c.y, e.c.physics.velocity.y = false, 80, -400
assert(e.step(.08).phase == "jump_throw" and e.jumps == 1 and e.held)
e.c.on_ground, e.c.y, e.c.physics.velocity.y = true, 100, 0
assert(e.step(.22).reason == "jump_landed" and not e.held and e.jumps == 1)
assert(e.step(.26).phase == "holding" and not e.held and e.jumps == 1)
e.request.jump_id = 2
assert(e.step(.30).jump_id == 2 and e.jumps == 2 and e.held)
assert(e.step(.70).reason == "jump_timeout" and not e.held)
assert(e.step(.80).phase == "holding" and e.jumps == 2)

for _, change in ipairs({
    function(a) a.request = nil end,
    function(a) a.request.phase = "engaged" end,
    function(a) a.request.task_id = "other" end,
    function(a) a.request.request_id = "other" end,
    function(a) a.request.goal_id = "other" end,
    function(a) a.request.map_id = 10 end,
    function(a) a.request.scene_generation = 7 end,
    function(a) a.request.hunt_version = 2 end,
    function(a) a.order.version, a.order.phase = 2, "wait" end,
    function(a) a.order = nil end,
    function(a) a.c.hp = 90 end,
    function(a) a.c.on_rope = true end,
    function(a) a.w.mobs = {} end,
    function(a) a.w.monsters_complete = false end,
    function(a) a.w.ready = false end,
    function(a) a.w.scene_generation = 4 end,
    function(a) a.control = {action="pause", task_id="m"} end,
    function(a) a.control = {action="cancel", task_id="m"} end,
    function(a) a.task = nil end,
}) do
    e = setup()
    e.step(0)
    assert(e.held)
    change(e)
    e.step(.04)
    assert(not e.held and e.jumps == 1)
    e.step(.08)
    assert(not e.held and e.jumps == 1)
end

e = setup()
e.reject = true
assert(e.step(0).reason == "jump_rejected")
e.reject = false
assert(e.step(.1).reason == "jump_rejected" and e.jumps == 1 and not e.held)
e = setup()
e.c.on_ground = false
assert(e.step(0).reason == "jump_rejected" and e.jumps == 0)
e.c.on_ground = true
e.step(.05)
assert(e.jumps == 0)
e = setup()
e.order.phase = "travel"; e.order.x, e.order.y = 130,100
e.step(0)
assert(e.jumps == 0 and not e.held)
print("jump throw: verified launch, rising window and movement handshake ok")
