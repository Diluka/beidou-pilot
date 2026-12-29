local obs = require("lib.observation.effects")
local c = { id = 2, hp = 4947, max_hp = 5512, mp = 426, buffs_status = "ok", buffs = {} }
local w = { instance_id = "local", ready = true, map_id = 211041600, scene_generation = 2 }
local mob = { active = true, template_id = 5130108, object_id = 7, undead = true }
local other = { active = true, template_id = 4230107, object_id = 8, undead = false }
local scene = { monsters_complete = true, monsters = { mob, other } }
local t = { index = 0, time = 0, script_id = "session" }
local ctx = { game = { world = w, character = c, scene = scene }, tick = t }
local function sample(prev)
    t.index, t.time = t.index + 1, t.time + 0.05
    return obs.observe(ctx, prev, 0.25)
end

local start = sample()
assert(start.mobs[7].undead and start.mobs[8].undead == false)
local matches = require("lib.combat.capabilities").matches
local damage = require("lib.skill_effects").describe({action="skill", skill_id=2301002, level=30}).effects[2]
assert(matches(damage, start.mobs[7]) and matches(damage, start.mobs[8]) == false)
other.template_id, other.undead = nil, nil
local unknown = sample(start)
assert(unknown.monsters_complete and unknown.mobs[8] and matches(damage, unknown.mobs[8]) == nil)
assert(select(2, obs.target(start, unknown, 8)) == "template_unknown")
other.template_id, other.undead = 4230107, false
local returned = sample(unknown)
assert(select(2, obs.target(start, returned, 8)) == "target_changed")
other.template_id, other.undead = 99, nil
c.mp = 402
local paid = sample(returned)
assert(paid.mp_delta == -24 and not paid.hp_delta and not paid.mobs[7].hp_delta and paid.mobs[8].undead == nil)
assert(not obs.target(start, paid, 7))
mob.hp_percent, mob.hp_sequence, mob.hp_source = 74, 1, "server_mob_hp"
local initial = sample(paid)
assert(not obs.target(paid, initial, 7) and initial.mobs[7].hp_delta == nil)
mob.hp_percent, mob.hp_sequence = 29, 2
local hit = sample(initial)
local result = assert(obs.target(initial, hit, 7))
assert(result.before == 74 and result.after == 29 and result.change == -45 and result.attribution == "unknown")
mob.hp_percent, mob.hp_sequence = 4, 3
local low = sample(hit)
assert(low.mobs[7].hp_delta == -25 and not obs.target(initial, low, 7))
scene.monsters = {}
local gone = sample(low)
assert(not obs.target(low, gone, 7))
scene.monsters = { mob }
mob.hp_percent, mob.hp_sequence = 2, 4
local back = sample(gone)
assert(not obs.target(low, back, 7) and not back.mobs[7].hp_delta)
for _, change in ipairs({
    function() w.instance_id = "remote" end,
    function() w.scene_generation = 3 end,
    function() w.map_id = 100000001 end,
    function() c.id = 3 end,
    function() t.script_id = "new" end,
    function() t.index = t.index + 1 end,
    function() t.time = t.time + 1 end,
    function() mob.template_id = 4230107 end,
    function() scene.monsters_complete = false end,
    function() mob.active = false end,
    function() mob.hp_source = nil end,
    function() mob.hp_sequence = 1 end,
    function() mob.hp_sequence = 5 end,
}) do
    scene.monsters_complete, mob.active, mob.hp_source = true, true, "server_mob_hp"
    mob.hp_percent, mob.hp_sequence = 85, 2
    local before = sample()
    mob.hp_percent, mob.hp_sequence = 30, 3
    change()
    local after = sample(before)
    assert(not obs.target(before, after, 7) and not (after.mobs and after.mobs[7] and after.mobs[7].hp_delta))
end

local before = sample()
c.hp = 5512
c.buffs = { { stat = "ACC", value = 20, buff_id = 2301004, remaining_ms = 200000 },
    { stat = "ACC", value = 1, disease = true } }
local after = sample(before)
assert(after.hp_delta == 565 and after.attribution == "unknown" and after.changes["buff:ACC"].after.source == 2301004)
assert(after.changes["disease:ACC"].after.value == 1 and not after.changes["buff:ACC"].before)
c.buffs[1].remaining_ms, c.buffs[2] = 199950, nil
local removed = sample(after)
assert(not removed.changes["buff:ACC"] and removed.changes["disease:ACC"].before.value == 1)
c.buffs_status = "unknown"
local missing = sample(removed)
assert(not missing.states_complete and not missing.changes)
c.buffs_status, c.buffs = "ok", {}
assert(not sample(missing).changes)
w.ready = false
assert(not sample(removed))
