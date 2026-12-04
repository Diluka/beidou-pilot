package.path = "bot/?.lua;" .. package.path
local crossmap = require("legacy.lib.follow_crossmap")
local route = {legs = {{map = 1, portal = "from"}, {map = 2, portal = "next"}}, goal = 3, index = 1,
    portal_wait = 5, generation = 7, graph = {}, mover = {}, path = {"already sent"}}
local function prepare()
    local bot = { behavior_kind = "follow", target = "Owner", config = {}}
    local state = {bot = bot, controller = "ctrl", follow_owner_binding = {id = 9},
        follow_crossmap = {requested = true, target = "Owner", name = "Owner", requested_at = 4, travel = route}}
    return crossmap.pause(state)
end
local handoff = prepare()
local memory = {bot = {target = "Owner", config = {}, mode = "follow"}, controller = "ctrl"}
assert(not crossmap.resume(memory, handoff, {map_id = 1, scene_generation = 7}, 6))
assert(not memory.follow_crossmap, "pending old portal cannot reach travel.step")
assert(crossmap.resume(memory, handoff, {map_id = 2, scene_generation = 8}, 6))
assert(memory.follow_crossmap.travel.index == 1 and memory.follow_crossmap.travel.portal_wait == 5)
assert(not memory.follow_crossmap.travel.mover and not memory.follow_crossmap.travel.path)
assert(memory.follow_owner_binding.id == 9 and memory.follow_crossmap_initialized)

local stale = {bot = {target = "Owner"}, controller = "different"}
assert(crossmap.resume(stale, prepare(), {map_id = 2, scene_generation = 8}, 6) and not stale.follow_crossmap)
local wrong_map = {bot = {target = "Owner"}, controller = "ctrl"}
assert(crossmap.resume(wrong_map, prepare(), {map_id = 3, scene_generation = 8}, 6))
assert(not wrong_map.follow_crossmap.travel and wrong_map.follow_crossmap.failed == "portal_result_unconfirmed")
local stopped = {bot = {target = "Owner"}, controller = "ctrl"}
assert(crossmap.resume(stopped, prepare(), {map_id = 1, scene_generation = 7}, 9))
assert(not stopped.follow_crossmap.travel and stopped.follow_crossmap.failed == "portal_result_unconfirmed")
print("follow handoff contract ok")
