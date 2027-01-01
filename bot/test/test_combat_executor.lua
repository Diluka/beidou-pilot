package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local directive = require("lib.combat.directive")
local progress = require("lib.combat.attack_progress")

assert(select(2, directive.parse_object_ids("7,9")) == nil)
assert(select(2, directive.parse_object_ids("7,x")) == "object_ids_invalid")
assert(select(2, directive.parse_object_ids("")) == "object_ids_missing")
local parsed = assert(directive.parse_object_ids("7,9"))
assert(parsed[1] == 7 and parsed[2] == 9)

local world = {character = {id = 1}, map_id = 100, scene_generation = 3}
local target = {object_id = 7, template_id = 100100}
local ring = {status = "ok", character_id = 1, map_id = 100, scene_generation = 3,
    observed_at_ms = 100, first_seq = 1, last_seq = 0, events = {}}
local cursor = progress.observe(nil, ring, world, target, 2001004)
local row = {seq = 1, at_ms = 110, parsed = true, skill_id = 2001004, targets = {}}
ring.observed_at_ms, ring.last_seq, ring.events[1] = 120, 1, row
local function observed() return select(2, progress.observe(cursor, ring, world, target, 2001004)) end
assert(not observed())
row.targets = {{object_id = 7, hits = {0, -1}}, {object_id = 8, hits = {100}}}
assert(not observed())
row.targets[1].hits = {0, 10}
assert(observed() == 1)
for _, key in ipairs({"map_id", "scene_generation", "character_id", "first_seq"}) do
    local value = ring[key]
    ring[key] = value + 1
    assert(not observed())
    ring[key] = value
end
target.template_id = 100101
assert(not observed())
target.template_id, row.at_ms = 100100, 90
assert(not observed())
row.at_ms = 110
cursor = progress.observe(cursor, ring, world, target, 2001004)
assert(not observed())
print("combat directive and attack progress algorithms passed")
