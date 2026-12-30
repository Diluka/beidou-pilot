local obs = require("lib.observation.effects")
local matches = require("lib.combat.capabilities").matches
local damage = require("lib.skill_effects").describe({action="skill", skill_id=2301002, level=30}).effects[2]
assert(matches(damage, {kind = "monster", undead = true}))
assert(matches(damage, {kind = "monster", undead = false}) == false)
assert(matches(damage, {kind = "monster"}) == nil)

local buffs = {{stat = "ACC", value = 20, buff_id = 2301004}, {stat = "ACC", value = 1, disease = true}}
local states = assert(obs.states({buffs_status = "ok", buffs = buffs}))
assert(states["buff:ACC"].source == 2301004 and states["disease:ACC"].value == 1)
assert(not obs.states({buffs_status = "unknown", buffs = buffs}))
assert(not obs.states({buffs_status = "ok", buffs = {buffs[1], buffs[1]}}))

-- 本端相邻的可信血条只能证明变化，不能证明归因。
local before = {index = 1, mobs = {[7] = {template_id = 5130108, first_tick = 1, hp = 74, sequence = 1}}}
local target = {template_id = 5130108, first_tick = 1, hp = 29, sequence = 2}
local after = {index = 2, mobs = {[7] = target}}
local hit = assert(obs.target(before, after, 7))
assert(hit.before == 74 and hit.after == 29 and hit.change == -45 and hit.attribution == "unknown")
for _, field in ipairs({"instance", "session", "scene", "map", "actor"}) do
    after[field] = 2
    assert(select(2, obs.target(before, after, 7)) == "scope_changed")
    after[field] = nil
end
for _, sequence in ipairs({1, 3}) do
    target.sequence = sequence
    assert(select(2, obs.target(before, after, 7)) == "hp_update_unconfirmed")
end
target.sequence, target.first_tick = 2, 2
assert(select(2, obs.target(before, after, 7)) == "target_changed")
target.template_id = nil
assert(select(2, obs.target(before, after, 7)) == "template_unknown")
after.mobs = {}
assert(select(2, obs.target(before, after, 7)) == "target_absent")
after.mobs = nil
assert(select(2, obs.target(before, after, 7)) == "monsters_incomplete")
