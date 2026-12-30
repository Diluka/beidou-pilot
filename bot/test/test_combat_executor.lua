package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local directive = require("lib.combat.directive")
local dead_zone = require("lib.combat.dead_zone")

assert(select(2, directive.parse_object_ids("7,9")) == nil)
assert(select(2, directive.parse_object_ids("7,x")) == "object_ids_invalid")
assert(select(2, directive.parse_object_ids("")) == "object_ids_missing")
local parsed = assert(directive.parse_object_ids("7,9"))
assert(parsed[1] == 7 and parsed[2] == 9)

local state = dead_zone.new()
dead_zone.observe(state, 100)
local caster = {left = 0, right = 400}
local target = {left = 100, right = 120}
assert(not dead_zone.record_miss(state, 2001004, caster, target))
assert(not dead_zone.record_miss(state, 2001004, caster, target))
assert(dead_zone.record_miss(state, 2001004, caster, target))
assert(dead_zone.covers(state, 2001004, caster, target))
dead_zone.record_hit(state)
assert(not dead_zone.covers(state, 2001004, {left = 0, right = 400}, {left = 140, right = 160}))
dead_zone.observe(state, 101)
assert(#dead_zone.samples(state, 2001004) == 0)
print("combat directive and dead-zone algorithms passed")
