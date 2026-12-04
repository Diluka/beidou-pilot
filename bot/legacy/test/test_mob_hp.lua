package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local io_module = require("lib.io")
local saved_event = io_module.event
local events = {}
io_module.event = function(_, kind, data)
    events[#events + 1] = {kind = kind, data = data}
    return true
end
local mob_hp = require("legacy.lib.mob_hp")

local function context(session_id)
    return {state = {}, tick = {time = 0, script_id = session_id}}
end

local function world(map_id, scene_generation)
    return {ready = true, map_id = map_id, scene_generation = scene_generation, mobs = {}}
end

local function mob(object_id, template_id, hp_sequence, hp_percent)
    return {object_id = object_id, template_id = template_id, hp_source = "server_mob_hp",
        hp_sequence = hp_sequence, hp_percent = hp_percent}
end

local function observe(ctx, current_world, time, mobs)
    ctx.tick.time = time
    if mobs ~= nil then current_world.mobs = mobs end
    mob_hp.observe(ctx, current_world)
end

local event_fields = {
    map_id = true, scene_generation = true, object_id = true, template_id = true,
    session_id = true, first_observed_at = true, hp_sequence = true, hp_before = true,
    hp_percent = true, delta_hp = true, damage_percent = true, hit_count = true,
}
local function assert_event(index, expected)
    local event = events[index]
    assert(event and event.kind == "observation/mob_hp_drop",
        "HP decrease must emit observation/mob_hp_drop")
    local count = 0
    for field in pairs(event.data) do
        count = count + 1
        assert(event_fields[field], "mob HP event has unexpected field " .. tostring(field))
    end
    assert(count == 12, "mob HP event must contain exactly the contracted fields")
    for field, value in pairs(expected) do
        assert(event.data[field] == value,
            "mob HP event " .. field .. " mismatch: expected " .. tostring(value)
                .. ", got " .. tostring(event.data[field]))
    end
end

-- The first trusted sample is only a baseline. Consecutive sequence decreases accumulate,
-- while a repeated sequence neither emits nor changes the prior valid baseline.
local ctx, current_world = context("damage-session"), world(100000000, 4)
observe(ctx, current_world, 10, {mob(11, 100100, 1, 90)})
assert(#events == 0, "the first HP sample must not emit damage")
observe(ctx, current_world, 11, {mob(11, 100100, 2, 70)})
assert(#events == 1)
assert_event(1, {map_id = 100000000, scene_generation = 4, object_id = 11, template_id = 100100,
    session_id = "damage-session", first_observed_at = 10, hp_sequence = 2,
    hp_before = 90, hp_percent = 70, delta_hp = 20, damage_percent = 20, hit_count = 1})
observe(ctx, current_world, 12, {mob(11, 100100, 2, 70)})
assert(#events == 1, "a repeated HP sequence must not count as another hit")
observe(ctx, current_world, 13, {mob(11, 100100, 3, 50)})
assert(#events == 2)
assert_event(2, {map_id = 100000000, scene_generation = 4, object_id = 11, template_id = 100100,
    session_id = "damage-session", first_observed_at = 10, hp_sequence = 3,
    hp_before = 70, hp_percent = 50, delta_hp = 20, damage_percent = 40, hit_count = 2})

-- Native input never changes HP within one sequence. A conflicting same-sequence value
-- therefore breaks continuity: reset totals, keep the conflicting sample as the new
-- baseline, and do not emit on the conflict itself.
events = {}
ctx, current_world = context("conflict-session"), world(100000006, 1)
observe(ctx, current_world, 1, {mob(17, 100107, 1, 90)})
observe(ctx, current_world, 2, {mob(17, 100107, 2, 70)})
observe(ctx, current_world, 3, {mob(17, 100107, 2, 65)})
assert(#events == 1, "a conflicting value at the same sequence must not emit damage")
observe(ctx, current_world, 4, {mob(17, 100107, 3, 55)})
assert(#events == 2)
assert_event(2, {object_id = 17, first_observed_at = 3, hp_sequence = 3,
    hp_before = 65, hp_percent = 55, delta_hp = 10, damage_percent = 10, hit_count = 1})

-- A rise updates the comparison baseline without discarding accumulated observed damage.
events = {}
ctx, current_world = context("recovery-session"), world(100000001, 1)
observe(ctx, current_world, 1, {mob(12, 100101, 10, 90)})
observe(ctx, current_world, 2, {mob(12, 100101, 11, 70)})
observe(ctx, current_world, 3, {mob(12, 100101, 12, 80)})
assert(#events == 1, "an HP increase must not emit damage")
observe(ctx, current_world, 4, {mob(12, 100101, 13, 60)})
assert(#events == 2)
assert_event(2, {first_observed_at = 1, hp_sequence = 13, hp_before = 80, hp_percent = 60,
    delta_hp = 20, damage_percent = 40, hit_count = 2})

-- Sequence gaps and unknown or untrusted values re-establish continuity without erasing
-- the same-instance totals. Only positive integer percentages from server_mob_hp are trusted.
events = {}
ctx, current_world = context("gap-session"), world(100000002, 2)
observe(ctx, current_world, 1, {mob(13, 100102, 1, 100)})
observe(ctx, current_world, 2, {mob(13, 100102, 2, 90)})
observe(ctx, current_world, 3, {mob(13, 100102, 4, 70)})
assert(#events == 1, "a skipped HP sequence must only establish a new baseline")
observe(ctx, current_world, 4, {mob(13, 100102, 5, 60)})
assert(#events == 2)
assert_event(2, {first_observed_at = 1, hp_sequence = 5, hp_before = 70, hp_percent = 60,
    delta_hp = 10, damage_percent = 20, hit_count = 2})
local invalid_samples = {
    {object_id = 13, template_id = 100102, hp_sequence = 6, hp_percent = 50},
    {object_id = 13, template_id = 100102, hp_source = "estimated", hp_sequence = 7, hp_percent = 50},
    mob(13, 100102, 8, 0),
    mob(13, 100102, 9, 101),
    mob(13, 100102, 10, 49.5),
}
for index, sample in ipairs(invalid_samples) do
    observe(ctx, current_world, 4 + index, {sample})
end
assert(#events == 2, "unknown and untrusted HP samples must not emit damage")
observe(ctx, current_world, 10, {mob(13, 100102, 11, 50)})
assert(#events == 2, "the first trusted sample after an observation gap must be a baseline")
observe(ctx, current_world, 11, {mob(13, 100102, 12, 40)})
assert(#events == 3)
assert_event(3, {first_observed_at = 1, hp_sequence = 12, hp_before = 50, hp_percent = 40,
    delta_hp = 10, damage_percent = 30, hit_count = 3})

-- A sequence rollback identifies a new instance window even when the object id is reused.
events = {}
ctx, current_world = context("rollback-session"), world(100000003, 1)
observe(ctx, current_world, 1, {mob(14, 100103, 10, 100)})
observe(ctx, current_world, 2, {mob(14, 100103, 11, 90)})
observe(ctx, current_world, 3, {mob(14, 100103, 2, 80)})
observe(ctx, current_world, 4, {mob(14, 100103, 3, 70)})
assert(#events == 2)
assert_event(2, {first_observed_at = 3, hp_sequence = 3, hp_before = 80, hp_percent = 70,
    delta_hp = 10, damage_percent = 10, hit_count = 1})

-- Changing the template on a reused object id also starts a fresh accumulation window.
events = {}
ctx, current_world = context("template-session"), world(100000004, 1)
observe(ctx, current_world, 1, {mob(15, 100104, 1, 100)})
observe(ctx, current_world, 2, {mob(15, 100104, 2, 90)})
observe(ctx, current_world, 3, {mob(15, 100105, 3, 80)})
observe(ctx, current_world, 4, {mob(15, 100105, 4, 70)})
assert(#events == 2)
assert_event(2, {template_id = 100105, first_observed_at = 3, hp_sequence = 4,
    hp_before = 80, hp_percent = 70, damage_percent = 10, hit_count = 1})

-- Map identity, scene generation, and readiness each delimit an observation window.
for _, reset in ipairs({"map_id", "scene_generation", "ready"}) do
    events = {}
    ctx, current_world = context("reset-" .. reset), world(200000000, 7)
    observe(ctx, current_world, 1, {mob(16, 100106, 1, 100)})
    observe(ctx, current_world, 2, {mob(16, 100106, 2, 90)})
    if reset == "map_id" then
        current_world.map_id = 200000001
    elseif reset == "scene_generation" then
        current_world.scene_generation = 8
    else
        current_world.ready = false
    end
    observe(ctx, current_world, 3, {mob(16, 100106, 3, 80)})
    if reset == "ready" then
        current_world.ready = true
        observe(ctx, current_world, 4, {mob(16, 100106, 3, 80)})
        observe(ctx, current_world, 5, {mob(16, 100106, 4, 70)})
    else
        observe(ctx, current_world, 4, {mob(16, 100106, 4, 70)})
    end
    assert(#events == 2, reset .. " reset must discard the old cumulative window")
    local expected_time = reset == "ready" and 4 or 3
    assert_event(2, {first_observed_at = expected_time, hp_before = 80, hp_percent = 70,
        delta_hp = 10, damage_percent = 10, hit_count = 1})
end

-- Targets accumulate independently. A partial mob list ends only the missing object's
-- window and never infers a death; a remaining object keeps its own totals.
events = {}
ctx, current_world = context("multi-session"), world(300000000, 9)
observe(ctx, current_world, 1, {mob(21, 200100, 1, 100), mob(22, 200200, 10, 80)})
observe(ctx, current_world, 2, {mob(21, 200100, 2, 90), mob(22, 200200, 11, 60)})
assert(#events == 2)
assert_event(1, {object_id = 21, damage_percent = 10, hit_count = 1})
assert_event(2, {object_id = 22, damage_percent = 20, hit_count = 1})
observe(ctx, current_world, 3, {mob(22, 200200, 12, 50)})
assert(#events == 3)
assert_event(3, {object_id = 22, first_observed_at = 1, hp_before = 60, hp_percent = 50,
    damage_percent = 30, hit_count = 2})
observe(ctx, current_world, 4, {mob(21, 200100, 3, 80), mob(22, 200200, 13, 50)})
assert(#events == 3, "a reappearing object must establish a new baseline after absence")
observe(ctx, current_world, 5, {mob(21, 200100, 4, 70), mob(22, 200200, 14, 40)})
assert(#events == 5)
assert_event(4, {object_id = 21, first_observed_at = 4, hp_before = 80, hp_percent = 70,
    damage_percent = 10, hit_count = 1})
assert_event(5, {object_id = 22, first_observed_at = 1, hp_before = 50, hp_percent = 40,
    damage_percent = 40, hit_count = 3})

io_module.event = saved_event
print("mob HP observation tests ok")
