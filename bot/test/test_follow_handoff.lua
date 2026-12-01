package.path = "bot/?.lua;" .. package.path
local crossmap = require("lib.follow_crossmap")
local route = {legs = {{map = 1, portal = "from"}, {map = 2, portal = "next"}}, goal = 3, index = 1,
    portal_wait = 5, generation = 7, graph = {}, mover = {}, path = {"already sent"}}
local function prepare(candidate, character_id)
    local bot = {mode = "follow", target = "Owner", config = {}}
    local state = {bot = bot, controller = "ctrl", follow_owner_binding = {id = 9},
        follow_crossmap = {requested = true, target = "Owner", name = "Owner", requested_at = 4, travel = candidate or route}}
    return crossmap.pause(state, character_id)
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
local armed = {legs=route.legs,goal=route.goal,index=1,generation=7,rope_portal_armed=5}
for _, sample in ipairs({{6, 7, true}, {8, 7, false}, {6, 8, false}}) do
    local memory = {bot={target="Owner"},controller="ctrl"}
    assert(crossmap.resume(memory, prepare(armed, 7), {map_id=2,scene_generation=8,character={id=sample[2]}}, sample[1]))
    if sample[3] then
        assert(memory.follow_crossmap.travel.rope_portal_armed == 5 and not memory.follow_crossmap.travel.path)
    else
        assert(not memory.follow_crossmap.travel and memory.follow_crossmap.failed == "portal_result_unconfirmed")
    end
end
print("follow handoff contract ok")
