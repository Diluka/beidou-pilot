-- Independent evidence cases from docs/V17_SKILL_RANGE_RESEARCH.md, not a combat policy test.
local range = require("lib.skill_range")

local result = range.resolve({
    action = "skill", skill_id = 2001005, level = 20,
    weapon = "wand", passives = {}, passives_complete = true,
})
local claw_magic = assert(result.effects[1])
assert(result.status == "known" and result.version == "V17" and claw_magic.branch == "ordinary_cast")
assert(claw_magic.target == "monster" and claw_magic.target_shape == "monster_rect")
assert(claw_magic.origin == "caster" and claw_magic.facing == "forward" and claw_magic.obstruction == "ignore_terrain")
local g = claw_magic.geometry
assert(g.kind == "forward_bands" and g.near_x == 50 and g.far_x == 300 and g.band_width == 20)
assert(g.center_y == -28 and g.half_height.distance == "band_near_edge" and g.half_height.divisor == 4)
assert(g.half_height.rounding == "floor")
local bolt = range.resolve({action = "skill", skill_id = 2001004, level = 1}).effects[1]
assert(bolt.obstruction == "directed_terrain" and bolt.geometry.far_x == 300)

local area = range.resolve({action = "skill", skill_id = 2321008, level = 30})
assert(area.status == "known" and area.effects[1].facing == "independent")
g = area.effects[1].geometry
assert(g.kind == "rectangle" and g.min_x == -400 and g.max_x == 400 and g.min_y == -350 and g.max_y == 250)
for _, case in ipairs({{1, -110, -82, 83}, {5, -120, -90, 90}, {30, -200, -150, 150}}) do
    local explosion = range.resolve({action = "skill", skill_id = 2111002, level = case[1]}).effects[1]
    assert(explosion.obstruction == "ignore_terrain" and explosion.facing == "independent")
    g = explosion.geometry
    assert(g.min_x == case[2] and g.max_x == -case[2] and g.min_y == case[3] and g.max_y == case[4])
end
local heal = range.resolve({action = "skill", skill_id = 2301002, level = 16})
assert(heal.status == "partial" and #heal.effects == 1 and heal.effects[1].target_filter == "undead")
assert(heal.effects[1].geometry.factor == 0.6 and heal.effects[1].geometry.raw.max_y == 200)
local summon = range.resolve({action = "skill", skill_id = 2121005, level = 5})
assert(summon.status == "partial" and summon.effects[1].origin == "summon")
assert(summon.effects[1].facing == "summon_target_count" and summon.effects[1].geometry.min_x == -200)
local secondary = range.resolve({action = "skill", skill_id = 3121006, level = 1})
assert(secondary.status == "partial" and secondary.effects[1].origin == "selected_hit_point")
assert(secondary.effects[1].phase == "secondary_targets")

local function check_projectiles(weapon, job, sid, passive_id, without, with)
    local passive_state = {}
    local r = {action = "skill", skill_id = sid, level = 10, weapon = weapon, job = job,
        passives = passive_state, passives_complete = true}
    local base = range.resolve(r)
    assert(base.status == "partial" and base.effects[1].geometry.far_x == without)
    assert(base.effects[1].geometry.near_x == nil and base.effects[1].obstruction == "directed_terrain")
    passive_state[tostring(passive_id)] = {level = 8}
    local trained = range.resolve(r)
    assert(trained.status == "partial" and trained.effects[1].geometry.far_x == with)
    local mod = trained.effects[1].modifiers[1]
    assert(mod.skill_id == passive_id and mod.level == 8 and mod.base_far_x == without and mod.bonus_x == with - without)
    assert(base.effects[1].geometry.far_x == without and r.passives == passive_state)
    local normal = range.resolve({action = "attack", weapon = weapon, job = job, passives = passive_state})
    assert(normal.status == "partial" and normal.skill_id == nil and normal.effects[1].geometry.far_x == with)
end
check_projectiles("bow", 300, 3001005, 3000002, 300, 420)
check_projectiles(1462001, 320, 3001004, 3000002, 300, 420)
check_projectiles("claw", 400, 4001344, 4000001, 200, 400)

local cygnus = range.resolve({action = "attack", weapon = "bow", job = 1300, passives = {[3000002] = 8, [13000001] = 2}})
assert(cygnus.effects[1].geometry.far_x == 330 and cygnus.effects[1].modifiers[1].skill_id == 13000001)
local unrelated = {[3000002] = 8, [4000001] = 8}
local gun = range.resolve({action = "attack", weapon = "gun", passives = unrelated})
assert(gun.effects[1].geometry.far_x == 200 and gun.effects[1].modifiers[1].skill_id == nil)
local normal = range.resolve({action = "attack", weapon = 1322005, job = 100, passives = unrelated})
assert(normal.status == "partial" and normal.effects[1].geometry.kind == "action_rectangle")
assert(normal.effects[1].facing == "mirror_x" and normal.effects[1].obstruction == "unknown")
assert(normal.effects[1].modifiers == nil and normal.effects[1].geometry.far_x == nil)
local slash = range.resolve({action = "skill", skill_id = 1001005, level = 1, weapon = 1322005, passives = unrelated})
assert(slash.status == "partial" and slash.effects[1].multiple_targets and slash.effects[1].geometry.kind == "action_rectangle")
assert(slash.effects[1].modifiers == nil and #slash.effects[1].missing == 2)
for _, weapon in ipairs({"blunt", 1422005, 1442007}) do
    local swing = range.resolve({action = "skill", skill_id = 1001004, level = 5, weapon = weapon})
    assert(swing.status == "partial" and swing.effects[1].missing[1] == "action_rectangle_coordinates")
end
for _, weapon in ipairs({"bow", "dagger", "wand"}) do
    assert(range.resolve({action = "skill", skill_id = 1001004, level = 5, weapon = weapon}).reason == "weapon_mismatch")
end

for _, query in ipairs({
    {action = "attack", weapon = "bow", passives = {}, passives_complete = true}, -- job not observed
    {action = "attack", weapon = "bow", job = 2300, passives = unrelated, passives_complete = true}, -- unsupported family
    {action = "attack", weapon = "bow", job = 300, passives = {}, passives_complete = false},
    {action = "attack", weapon = "bow", job = 300, passives_complete = true}, -- no observed skill table
    {action = "attack", weapon = "bow", job = 300, passives = {[3000002] = 9}, passives_complete = true},
}) do
    local unresolved = range.resolve(query)
    assert(unresolved.status == "partial" and unresolved.effects[1].geometry.far_x == nil)
end
local wrong_weapon = range.resolve({action = "skill", skill_id = 4001344, level = 10, weapon = "bow"})
assert(wrong_weapon.applicability == "not_applicable" and wrong_weapon.reason == "weapon_mismatch" and #wrong_weapon.effects == 0)
local wrong_job = range.resolve({action = "skill", skill_id = 3001005, level = 10, weapon = "bow",
    job = 1300, passives = {[13000001] = 8}})
assert(wrong_job.applicability == "not_applicable" and wrong_job.reason == "job_mismatch" and #wrong_job.effects == 0)
assert(range.resolve({action = "attack"}).reason == "weapon_unknown")
assert(range.resolve({action = "skill", skill_id = 2001005}).reason == "skill_level_unverified")
assert(range.resolve({action = "skill", skill_id = 2001005, level = 0}).reason == "not_learned")
assert(range.resolve({action = "skill", skill_id = 99999999, level = 1}).reason == "unrecognized_skill_id")
local bomb = range.resolve({action = "skill", skill_id = 4211006, level = 1})
assert(bomb.status == "unknown" and bomb.reason == "insufficient_evidence" and #bomb.effects == 0)
local passive = range.resolve({action = "skill", skill_id = 3000002, level = 8})
assert(passive.applicability == "not_applicable" and passive.classification == "passive" and passive.modifier.per_level == 15)
assert(#passive.effects == 0)
assert(range.resolve({action = "skill", skill_id = 2101002, level = 15}).classification == "displacement")

-- Each evaluation produces an independent descriptor.
claw_magic.geometry.far_x = 1
local again = range.resolve({action = "skill", skill_id = 2001005, level = 20, passives = unrelated})
assert(again.effects[1].geometry.far_x == 300 and again.effects[1].modifiers == nil)
