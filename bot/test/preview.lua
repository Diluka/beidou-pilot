package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local geometry = require("lib.hunt.geometry")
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
