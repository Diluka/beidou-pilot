local range = require("lib.hunt_range")
local ch = {x = 100, y = 200, magic_origin_is_caster = true, mp = 60, job = 200,
    skills = {["2001005"] = {level = 20}, ["2001004"] = {level = 20}}, skills_complete = true}
local weapon = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1372005}}}
local claw = range.resolve({attack_mode = "skill", attack_skill_id = 2001005, skill_mp_cost = 20}, ch, weapon)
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

local bolt = range.resolve({attack_mode = "skill", attack_skill_id = 2001004}, ch, weapon)
assert(check(bolt, 153, 164, 161, 196, "right", true) == "inside")
assert(check(bolt, 153, 164, 161, 196, "right", false) == "blocked")
assert(select(2, check(bolt, 153, 164, 161, 196)) == "terrain_clearance_unknown")
local bolt_stance = assert(range.approach(bolt, ch, distant, {segments = {0, 600, 200, 200}}))
assert(bolt_stance.x == stance.x and select(2, range.aim(bolt, bolt_stance, distant)) == "terrain_clearance_unknown",
    "a proposed position provides geometry but never a terrain clearance result")
local genesis = require("lib.skill_range").resolve({action = "skill", skill_id = 2321008, level = 30})
assert(check(genesis, 85, -140, 105, -130, "left") == "inside")
assert(select(2, check(genesis, 85, 450, 105, 470, "right")) == "out_of_range_y")

local config = {attack_mode = "skill", attack_skill_id = 2001005, skill_mp_cost = 20,
    attack_range = 4000, min_range = 8, ranged_skill_level = 8}
ch.mp = 19
local normal = range.resolve(config, ch, weapon)
assert(normal.action == "attack" and normal.effects[1].geometry.kind == "action_rectangle")
assert(select(2, check(normal, 102, 177, 118, 202)) == "action_rect_unknown")
ch.mp = nil
assert(range.resolve(config, ch, weapon).reason == "mp_unknown", "unknown MP is not low MP")
ch.mp = 20
assert(range.resolve(config, ch, weapon).skill_id == 2001005)
ch.skills = {}
assert(range.resolve(config, ch, weapon).reason == "skill_level_unverified")
local bomb = range.resolve({attack_mode = "skill", attack_skill_id = 4211006}, ch, weapon)
assert(select(2, check(bomb, 102, 177, 118, 202)) == "insufficient_evidence")

-- A known far endpoint (including the passive modifier) does not prove the
-- outside boundary when the native near endpoint could reverse the scan.
ch.job = 300
weapon.equipped[1].item_id = 1452051
local base = range.resolve({attack_mode = "ranged"}, ch, weapon)
assert(base.effects[1].geometry.far_x == 300)
assert(select(2, check(base, 449, 120, 471, 202)) == "projectile_bounds_unknown")
ch.skills["3000002"] = {level = 8}
local trained = range.resolve({attack_mode = "ranged"}, ch, weapon)
assert(trained.effects[1].geometry.far_x == 420)
assert(select(2, check(trained, 449, 120, 471, 202, "right", true)) == "projectile_bounds_unknown")
assert(select(2, check(trained, 520, 120, 529, 202)) == "projectile_bounds_unknown")
weapon.checksums_valid = false
assert(range.resolve({attack_mode = "ranged"}, ch, weapon).reason == "weapon_unknown")
