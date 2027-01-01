local actions = dofile("bot/test/fixtures/weapon.lua")
local range = require("lib.hunt_range")
local ch = {x = 100, y = 200, magic_origin_is_caster = true, mp = 60, job = 200,
    skills = {["2001005"] = {level = 20}, ["2001004"] = {level = 20}}, skills_complete = true}
local weapon = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1372005}}}
local claw = range.query(2001005, ch, weapon)
local function check(shot, left, top, right, bottom, side, clearance)
    return range.evaluate(shot, ch, {object_id = 7, attack_rect = {left = left, top = top, right = right, bottom = bottom}},
        side or "right", clearance ~= nil and function(skill, object, direction)
            assert(skill == 2001004 and object == 7 and direction == (side or "right"))
            return clearance
        end or nil)
end

-- At the near band X 150..170, Y 160..184. Edge-only contact doesn't intersect.
assert(check(claw, 120, 165, 152, 205) == "inside", "near footpoint can overlap first band")
assert(check(claw, 120, 165, 150, 205) == "outside", "no overlap at exact X edge")
assert(select(2, check(claw, 155, 184, 158, 206)) == "out_of_range_y")
assert(check(claw, 153, 159, 161, 164) == "inside")
assert(check(claw, 153, 140, 161, 159) == "outside")
assert(check(claw, 153, 140, 161, 159, "left") == "outside")
assert(check(claw, 39, 159, 47, 164, "left") == "inside", "mirror of X must preserve Y")
assert(check(claw, 398, 178, 412, 206) == "inside", "last interval is clipped, partial overlap at 300px")
assert(select(2, check(claw, 400, 178, 420, 206)) == "out_of_range_x")
assert(check(claw, 153, 164, 161, 196, "right", false) == "inside", "wall does not change Magic Claw geometry")
local distant = {x = 525, attack_rect = {left = 510, right = 540, top = 160, bottom = 200}}
local stance = assert(range.approach(claw, ch, distant, {segments = {0, 600, 200, 200}}))
assert(stance.x > 210 and stance.x < 300 and range.aim(claw, stance, distant) == "inside")
assert(range.approach(claw, ch, distant, {segments = {0, 200, 200, 200}}) == nil,
    "an unreachable attack stance must not drive the actor off the platform")
assert(select(2, range.evaluate(claw, ch, {x = 160, y = 200}, "right")) == "target_rect_unknown")
ch.magic_origin_is_caster = false
assert(select(2, check(claw, 153, 164, 161, 196)) == "magic_origin_unknown")
ch.magic_origin_is_caster = true

local bolt = range.query(2001004, ch, weapon)
assert(check(bolt, 153, 164, 161, 196, "right", true) == "inside")
assert(check(bolt, 153, 164, 161, 196, "right", false) == "blocked")
assert(select(2, check(bolt, 153, 164, 161, 196)) == "terrain_clearance_unknown")
local bolt_stance = assert(range.approach(bolt, ch, distant, {segments = {0, 600, 200, 200}}))
assert(bolt_stance.x == stance.x and select(2, range.aim(bolt, bolt_stance, distant)) == "terrain_clearance_unknown",
    "a proposed position provides geometry but never a terrain clearance result")
local genesis = require("lib.skill_range").resolve({action = "skill", skill_id = 2321008, level = 30})
assert(check(genesis, 85, -140, 105, -130, "left") == "inside")
assert(select(2, check(genesis, 85, 450, 105, 470, "right")) == "out_of_range_y")

local normal = range.query(nil, ch, weapon)
assert(normal.action == "attack" and normal.effects[1].geometry.kind == "action_rectangle")
assert(select(2, check(normal, 102, 177, 118, 202)) == "action_rect_unknown")
ch.skills = {}
assert(range.query(2001005, ch, weapon).reason == "skill_level_unverified")
local bomb = range.query(4211006, ch, weapon)
assert(select(2, check(bomb, 102, 177, 118, 202)) == "insufficient_evidence")

-- A known far endpoint (including the passive modifier) does not prove the
-- outside boundary when the native near endpoint could reverse the scan.
ch.job = 300
weapon.equipped[1].item_id = 1452051
local base = range.query(nil, ch, weapon)
assert(base.effects[1].geometry.far_x == 300)
assert(select(2, check(base, 449, 120, 471, 202)) == "projectile_bounds_unknown")
ch.skills["3000002"] = {level = 8}
local trained = range.query(nil, ch, weapon)
assert(trained.effects[1].geometry.far_x == 420)
assert(select(2, check(trained, 449, 120, 471, 202, "right", true)) == "projectile_bounds_unknown")
assert(select(2, check(trained, 520, 120, 529, 202)) == "projectile_bounds_unknown")
weapon.checksums_valid = false
assert(range.query(nil, ch, weapon).reason == "weapon_unknown")

-- For the named mace, test the action alternatives, not their enclosing box.
weapon.checksums_valid, weapon.equipped[1].item_id = true, 1322005
ch.job = 100
ch.attack_profile = {weapon_id = 1322005, family = "mace", action_set = 1, move_action = 4, actions = actions.mace}
ch.skills = {["1001004"] = {level = 5}}
local mace = range.query(nil, ch, weapon)
assert(check(mace, 144, 174, 146, 182) == "inside")
assert(check(mace, 54, 174, 56, 182, "left") == "inside")
assert(check(mace, 108, 174, 112, 182) == "variable")
assert(check(mace, 90, 140, 95, 144) == "outside", "empty part of the enclosing box is not selectable")
local slash = range.query(1001004, ch, weapon)
assert(check(slash, 144, 174, 146, 182) == "inside")
assert(check(slash, 122, 174, 125, 182) == "variable")
assert(range.may_overlap(slash, ch, {attack_rect={left=122,right=125,top=174,bottom=182}}, "right"))
ch.attack_profile.actions = {}
assert(select(2, check(range.query(nil, ch, weapon), 144, 174, 146, 182)) == "action_rect_unknown")

local function mob(id, l, t, r, b)
    return {x = l, object_id = id, active = true, attack_rect = {left = l, top = t, right = r, bottom = b}}
end
ch.job = 300
ch.attack_profile = {weapon_id = 1452051, family = "bow", action_set = 3, move_action = 4, actions = actions.bow}
ch.skills = {["3001005"] = {level = 10}}
weapon.equipped[1].item_id = 1452051
assert(range.query(3001005, ch, weapon).reason == "inventory_unknown")
weapon.items = {}
assert(range.query(3001005, ch, weapon).reason == "projectile_ammo_unverified")
weapon.items = {{item_id = 2060000, quantity = 10}}
local bow = range.query(3001005, ch, weapon)
local far_target = mob(7, 440, 153, 444, 204)
local complete = {monsters_complete = true, mobs = {far_target}}
assert(range.evaluate(bow, ch, far_target, "right", nil, complete) == "outside")
ch.skills["3000002"] = {level = 8}
bow = range.query(3001005, ch, weapon)
local rays = 0
local function clear_bow(skill, object, direction, far)
    assert(skill == 3001005 and object == 7 and direction == "right" and far == 420)
    rays = rays + 1
    return true
end
for _, pose in ipairs({2, 8, 4}) do
    ch.attack_profile.move_action = pose
    assert(range.evaluate(bow, ch, far_target, "right", clear_bow, complete) == "inside")
end
assert(range.approach(bow, ch, mob(7, 640, 153, 644, 204), {segments={0,700,200,200}}, complete))
local edge = mob(11, 191, 193, 192, 194)
assert(select(2, range.evaluate(bow, ch, edge, "right", nil, {monsters_complete=true, mobs={edge}}))
    == "projectile_scan_varies", "the two near origins have distinct 20px Y phases")
complete.mobs[2] = mob(9, 120, 150, 129, 172)
assert(select(2, range.evaluate(bow, ch, far_target, "right", clear_bow, complete)) == "projectile_melee_fallback_possible")
complete.mobs[2] = edge
assert(select(2, range.evaluate(bow, ch, far_target, "right", clear_bow, complete)) == "projectile_target_varies")
complete.mobs[2] = {object_id=9, active=true}
assert(select(2, range.evaluate(bow, ch, far_target, "right", clear_bow, complete)) == "projectile_scene_rect_unknown")
assert(select(2, range.evaluate(bow, ch, far_target, "right", clear_bow)) == "projectile_scene_incomplete")
assert(rays == 3, "unverified shots never query the native terrain")

-- 同一技能换弩后只能用弩矢。低于脚点 8px 的小框只接触弓的 swingT3，弩不可照搬。
complete.mobs[2] = mob(9, 120, 208, 129, 212)
assert(select(2, range.evaluate(bow, ch, far_target, "right", clear_bow, complete)) == "projectile_melee_fallback_possible")
ch.job = 320
ch.attack_profile = {weapon_id = 1462003, family = "crossBow", action_set = 4, move_action = 4,
    actions = actions.crossBow}
weapon.equipped[1].item_id = 1462003
assert(range.query(3001005, ch, weapon).reason == "projectile_ammo_unverified")
weapon.items = {{item_id = 2061000, quantity = 10}}
local crossbow = range.query(3001005, ch, weapon)
assert(range.evaluate(crossbow, ch, far_target, "right", clear_bow, complete) == "inside")
complete.mobs[2] = mob(9, 120, 180, 129, 195)
assert(select(2, range.evaluate(crossbow, ch, far_target, "right", clear_bow, complete))
    == "projectile_melee_fallback_possible")
assert(rays == 4)

-- 弩每目标消耗两条原版射线。前方六只被挡，背面可射；撤掉背面怪后还能轮到正面第七只。
local turret = require("lib.combat.directive").turret
local scene = {character = ch, monsters_complete = true, mobs = {}}
for i = 1, 7 do
    local x = ch.x + 110 + 10 * i
    scene.mobs[i] = mob(i, x, 160, x + 10, 200)
end
scene.mobs[8] = mob(8, ch.x - 180, 160, ch.x - 170, 200)
for _, target in ipairs(scene.mobs) do target.y = ch.y end
crossbow.free_aim = true
local function ray(_, id)
    rays = rays + 2
    assert(rays <= 12)
    return id >= 7
end
rays = 0
local back, side = turret({}, scene, crossbow, "right", ray, nil, 0)
assert(side == "left" and back.object_id == 8)
scene.mobs[8], rays = nil, 0
assert(not turret({}, scene, crossbow, "right", ray, nil, 0))
rays = 0
assert(turret({}, scene, crossbow, "right", ray, nil, 1).object_id == 7)

-- 右侧贴身，左侧一远一近。远怪被挡不能饿死近怪；换序后同样能射，转身时重验。
local open_side = require("lib.combat.directive").open_side
local close = mob(1, 115, 152, 135, 200)
local wall = mob(2, -90, 152, -70, 200)
local clear = mob(7, 30, 152, 50, 200)
for _, list in ipairs({{close, wall, clear}, {close, clear, wall}}) do
    scene.mobs, rays = list, 0
    local target, offset = open_side(scene, bow, list, "left", ray)
    assert(rays == 2)
    if list[2] == wall then
        assert(not target)
        rays = 0
        target, offset = open_side(scene, bow, list, "left", ray, offset)
    end
    assert(target == clear and rays == 2)
    assert(not open_side(scene, bow, list, "left", function() return false end, offset))
end

-- 预测用双方速度和实际步长。原始怪物框不得被预测覆盖，也不能凭预测直接出手。
local motion = require("lib.combat.motion")
local moving = mob(9, 175, 155, 195, 200)
moving.x, moving.y = 185, 200
scene.mobs = {moving}
ch.physics = {step_ms = 30, velocity = {x = 0, y = 0}}
assert(not motion.pressure(scene, crossbow))
moving.velocity = {x = -125, y = 0, source = "native"}
assert(not motion.pressure(scene, crossbow), "crossing a scan origin is not a melee swing")
moving.x, moving.attack_rect.left, moving.attack_rect.right = 156, 140, 172
assert(motion.pressure(scene, crossbow).right.step == 3)
ch.physics.velocity.x = -125
assert(not motion.pressure(scene, crossbow))
ch.physics.velocity.x, ch.physics.step_ms = 0, 20
assert(not motion.pressure(scene, crossbow))
ch.physics.step_ms = 30
moving.attack_rect.top, moving.attack_rect.bottom = 80, 110
assert(not motion.pressure(scene, crossbow))
moving.velocity.y = 180
assert(motion.pressure(scene, crossbow).right and moving.attack_rect.bottom == 110)
moving.attack_rect = {left=529, right=545, top=160, bottom=200}
moving.x, moving.velocity.y = 537, 0
assert(motion.entering(crossbow, ch, moving, "right"))
assert(range.evaluate(crossbow, ch, moving, "right", clear_bow, scene) == "outside")
moving.velocity.x = 125
assert(not motion.entering(crossbow, ch, moving, "right"))
ch.physics.velocity = nil
assert(not motion.pressure(scene, crossbow))
