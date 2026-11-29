package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local shortcut = require("lib.shortcut")

local graph = {model = {stand_height = 70}, platforms = {
    {left = -500, right = 0, segments = {-500,0,274,274}},
    {left = 5700, right = 5900, segments = {5700,5900,454,454}},
}}
local portals = {
    {index=26, name="hp01", x=-377, y=273, type=10, target_map_id=100000000, target_name="hp01_1"},
    {index=27, name="hp01_1", x=5801, y=454, type=10, target_map_id=100000000, target_name="hp01"},
}

local edges = shortcut.candidates(graph, 100000000, portals)
assert(shortcut.catalog_version == 1 and #edges == 2, "both independently verified directions are enabled")
assert(edges[1].from == 1 and edges[1].to == 2 and edges[1].activation == "up"
    and edges[1].shortcut_id == "v1:100000000:26:hp01:27:hp01_1"
    and edges[1].destination == 5801 and edges[1].target_y == 454)
assert(edges[2].from == 2 and edges[2].to == 1, "reverse direction has its own verified rule")
assert(shortcut.attach(graph, 100000000, portals) == graph.shortcuts and #graph.shortcuts == 2)

local function rejected(change)
    local copy = {
        {index=26, name="hp01", x=-377, y=273, type=10, target_map_id=100000000, target_name="hp01_1"},
        {index=27, name="hp01_1", x=5801, y=454, type=10, target_map_id=100000000, target_name="hp01"},
    }
    change(copy)
    assert(#shortcut.candidates(graph, 100000000, copy) == 0)
end

rejected(function(copy) copy[1].target_map_id = 100000001 end)
rejected(function(copy) copy[1].script = "shortcut" end)
rejected(function(copy) copy[1].script = "" end)
rejected(function(copy) copy[1].malformed = true end)
rejected(function(copy) copy[1].x = -376 end)
rejected(function(copy) copy[1].type = 2 end)
rejected(function(copy) copy[2].target_name = "other" end)
rejected(function(copy) copy[3] = {index=99, name="hp01", x=-377, y=273, type=10,
    target_map_id=100000000, target_name="hp01_1"} end)
rejected(function(copy) copy[2] = nil end)
assert(#shortcut.candidates(graph, 102000000, portals) == 0, "another map cannot reuse the catalog entry")

local same_platform = {model = {stand_height = 70}, platforms = {
    {left = -500, right = 5900, segments = {-500,5900,454,454}},
}}
assert(#shortcut.candidates(same_platform, 100000000, portals) == 0,
    "the platform-node planner cannot represent a same-platform shortcut")

print("shortcut catalog tests ok")
