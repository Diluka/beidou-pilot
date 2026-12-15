package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local geometry = require("lib.hunt.geometry")
local observations = require("lib.hunt.observations")
local terrain = require("lib.terrain")
local function navigation() return dofile("bot/test/fixtures/synthetic.lua").navigation end
local nav = navigation()
local graph = assert(terrain.build(nav))
local version = geometry.version(nav)
assert(version:match("^t1%-%x%x%x%x%x%x%x%x$") and version == geometry.version(navigation()))
assert(not geometry.version({terrain_left = 1}))
local variant = navigation()
variant.platforms[1].segments[3] = 90 -- unchanged reference height, changed slope
assert(version ~= geometry.version(variant))
variant = navigation()
variant.candidates.drop = {3, 2, 170, 200, 40}
assert(version ~= geometry.version(variant))
variant = navigation()
variant.ropes[1].x = 271
assert(version ~= geometry.version(variant))
local edges = geometry.edges(graph)
assert(#edges == 3 and edges[1][1] == 1 and edges[1][2] == 2)
assert(edges[2][1] == 2 and edges[2][2] == 3 and edges[3][1] == 3 and edges[3][2] == 4)

local character = {id = 7, job = 100, level = 10, skills_complete = true, skills = {[1001004] = {level = 1}},
    x = 25, y = 100, on_ground = true, party = {status = "joined", generation = 3, id = 8, member_ids = {9, 7}}}
local ctx = {game = {character = character}, scene = {terrain = {monster_spawns = {}}}, shared = {read = function() end}}
local manager = {active_request = {request_id = "r"}, sessions = {}}
local inv = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 123}, {slot = -1, item_id = 245}}}
local world = {map_id = 1, scene_generation = 2, inventory_info = inv}
local function capture(static) return observations.capture(ctx, manager, world, graph, false, static) end
local p = capture(true)
assert(p.policy == "free" and p.terrain_version == version and p.roster and p.skill_profile and p.equipment)
assert(#p.edges == 3 and #p.platforms == 4 and not capture().edges)
character.party.member_ids = {7, 9}
assert(capture().roster == p.roster)
inv.equipped[2].item_id = 246
assert(capture().equipment ~= p.equipment)
manager.active_request.skill_id = 1001004
assert(capture().skill_profile ~= p.skill_profile)
character.skills_complete = false
assert(not capture().skill_profile)
manager.coord = {live = {phase = "hold"}}
assert(not capture().policy)
manager.coord = {live = {party_id = 8, party_generation = 3, participants = "7,9", character_id = 7,
    request_id = "r", phase = "active", map_id = 1, scene_generation = 2, epoch = "e", generation = 1,
    platforms = "1:0:100", terrain_version = version}, applied = {epoch = "e", generation = 1, result = "positioning"}}
p = capture()
assert(p.policy == "experience" and p.zone == "1:0:100" and p.positioning and p.scope == "e:1" and p.participant_count == 2)
print("Hunt preview terrain, profiles and adoption observations: ok")
