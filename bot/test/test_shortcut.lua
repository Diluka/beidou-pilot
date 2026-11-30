package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local shortcut,terrain = require("lib.shortcut"),require("lib.terrain")

local graph = {model = {stand_height = 70}, platforms = {
    {left = -500, right = 0, segments = {-500,0,274,274}},
    {left = 5700, right = 5900, segments = {5700,5900,454,454}},
}}
local portals = {
    {index=26, name="hp01", x=-377, y=273, type=10, target_map_id=100000000, target_name="hp01_1"},
    {index=27, name="hp01_1", x=5801, y=454, type=10, target_map_id=100000000, target_name="hp01"},
}

local edges = shortcut.candidates(graph, 100000000, portals)
assert(shortcut.catalog_version == 2 and #edges == 2, "both independently verified directions are enabled")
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

local function ellinia_graph()
    return {model={stand_height=70,min_platform_width=20,jump_rise=77,drop_min=20,drop_max=300,rope_grab=80},platforms={
        {left=-508,right=1129,segments={-508,1129,-3787,-3787}},
        {left=-426,right=213,segments={-426,213,-3840,-3840}},
    },walls={},ropes={},rope_nodes={},terrain_left=-508,terrain_right=1129,
        candidates={walk={},step={},jumpup={},drop={},rope={}}}
end
local jobin={{index=26,name="jobin00",x=334,y=-3987,type=7,target_map_id=999999999,
    target_name="",script="enterMagiclibrar"}}
local ellinia=ellinia_graph()
assert(#shortcut.attach(ellinia,101000000,jobin)==0)
assert(#ellinia.verified_jumps==1 and ellinia.verified_jumps[1]=="v2:101000000:jobin00:upper-canopy")
assert(table.concat(ellinia.verified_jumpups,",")=="1,2,-420,-420,53")
local jump_path=assert(terrain.plan(ellinia,1,2,{max_jump_height=77}))
assert(#jump_path==1 and jump_path[1].kind=="jumpup" and jump_path[1].rise==53)
local changed=ellinia_graph()
jobin[1].script="other"
shortcut.attach(changed,101000000,jobin)
assert(#changed.verified_jumps==0 and #changed.verified_jumpups==0 and #changed.candidates.jumpup==0,
    "unknown scripted portals never receive the verified jump")

local north={model={stand_height=70,min_platform_width=20,jump_rise=77,drop_min=20,drop_max=300,rope_grab=80},platforms={
    {left=-1313,right=-464,segments={-1014,-985,1789,1785}},
    {left=-841,right=-202,segments={-841,-808,1741,1726}},
    {left=-1728,right=-950,segments={-1040,-997,1718,1722,-997,-950,1722,1738}},
},walls={},ropes={},rope_nodes={},terrain_left=-1821,terrain_right=80,
    candidates={walk={},step={},jumpup={},drop={},rope={}}}
local west={{index=13,name="west00",x=-1642,y=1561,type=2,target_map_id=101010100,
    target_name="east00"}}
shortcut.attach(north,101010000,west)
assert(#north.verified_jumps==1
    and north.verified_jumps[1]=="v2:101010000:west00:under-west-branch")
assert(table.concat(north.verified_jumpups,",")=="1,3,-1000,-1000,65")
local north_path=assert(terrain.plan(north,1,3,{max_jump_height=77}))
assert(#north_path==1 and north_path[1].kind=="jumpup" and math.abs(north_path[1].rise-65)<=1
    and north_path[1].verified_jump_id=="v2:101010000:west00:under-west-branch",
    string.format("north path mismatch: count=%s kind=%s rise=%s", #north_path,
        north_path[1] and tostring(north_path[1].kind), north_path[1] and tostring(north_path[1].rise)))
west[1].target_name="other"
shortcut.attach(north,101010000,west)
assert(#north.verified_jumps==0 and #north.verified_jumpups==0,
    "changed north-suburb portal metadata never receives the verified jump")

local instructor = {
    model = { stand_height = 70, min_platform_width = 20, jump_rise = 77, drop_min = 4, drop_max = 300, rope_grab = 80 },
    platforms = {
        { left = -513, right = -288, segments = { -513, -288, 977, 977 } },
        { left = -736, right = -505, segments = { -736, -505, 914, 950 } },
        { left = -932, right = -292, segments = { -932, -292, 851, 851 } },
        { left = -967, right = 84, segments = { -967, 84, -1130, -1000 } },
        { left = -878, right = -393, segments = { -878, -393, -1184, -1295 } },
        { left = -404, right = -211, segments = { -404, -211, -1356, -1380 } },
        { left = -915, right = -383, segments = { -915, -700, -1546.5, -1546.5, -500, -383, -1441, -1436 } },
        { left = -803, right = -665, segments = { -803, -665, -1612, -1620 } },
        { left = -36, right = 626, segments = { -36, 626, 239.11111111111, 239.11111111111 } },
        { left = -937, right = -35, segments = { -937, -35, 261.64893617021, 261.64893617021 } },
    },
    walls = {},
    ropes = {},
    rope_nodes = {},
    terrain_left = -967,
    terrain_right = 626,
    candidates = { walk = {}, step = {}, jumpup = { 1, 2, -300, -600, 18 },
        drop = { 9, 10, 600, -900, 50, 9, 10, -28, -70.5, 19.648936170212778 }, rope = {} },
}
local east =
    { { index = 28, name = "east00", x = 853, y = 2096, type = 2, target_map_id = 101010100, target_name = "west00" } }
shortcut.attach(instructor, 101020000, east)
local competing_jump = assert(terrain.plan(instructor, 1, 2, { max_jump_height = 77 }))
assert(
    competing_jump[1].x == -300 and competing_jump[1].verified_jump_id == nil,
    "a competing native jump on the same platform pair must not inherit verified identity"
)
instructor.candidates.jumpup = {}
shortcut.attach(instructor, 101020000, east)
assert(
    #instructor.verified_jumps == 6 and #instructor.verified_jumpups == 30,
    string.format(
        "the exact instructor-map geometry must expose all six verified jumps: ids=%d values=%d list=%s",
        #instructor.verified_jumps,
        #instructor.verified_jumpups,
        table.concat(instructor.verified_jumps, ",")
    )
)
local pairs = { { 1, 2 }, { 2, 3 }, { 4, 5 }, { 5, 6 }, { 6, 7 }, { 7, 8 } }
for index, pair in ipairs(pairs) do
    local path = assert(terrain.plan(instructor, pair[1], pair[2], { max_jump_height = 77 }))
    assert(
        #path == 1 and path[1].kind == "jumpup" and path[1].verified_jump_id == instructor.verified_jumps[index],
        "every instructor-map verified jump must remain bound to its exact edge"
    )
end
assert(#instructor.verified_drops == 1 and instructor.verified_drops[1] == "v3:101020000:rope4-to-rope5:adjacent-drop")
local rejected = {}
local drop_path = assert(
    terrain.plan(instructor, 9, 10, { max_jump_height = 77, drop_policy = "conservative", drop_rejections = rejected })
)
assert(
    #drop_path == 1
        and drop_path[1].kind == "drop"
        and drop_path[1].x == -28
        and drop_path[1].destination == -70.5
        and drop_path[1].verified_drop_id == instructor.verified_drops[1]
        and rejected.count == 1,
    string.format(
        "only the exact verified candidate may bypass conservative rejection: x=%s destination=%s id=%s rejected=%s",
        tostring(drop_path[1].x), tostring(drop_path[1].destination), tostring(drop_path[1].verified_drop_id),
        tostring(rejected.count)
    )
)
east[2] = { index = 28, name = "other", x = 0, y = 0, type = 2, target_map_id = 0, target_name = "other" }
shortcut.attach(instructor, 101020000, east)
assert(#instructor.verified_jumps == 0 and #instructor.verified_drops == 0, "duplicate portal index must fail closed")
east[2] = { index = 99, name = "east00", x = 0, y = 0, type = 2, target_map_id = 0, target_name = "other" }
shortcut.attach(instructor, 101020000, east)
assert(#instructor.verified_jumps == 0 and #instructor.verified_drops == 0, "duplicate portal name must fail closed")
east[2] = nil
east[1].y = 2095
shortcut.attach(instructor, 101020000, east)
assert(
    #instructor.verified_jumps == 0
        and #instructor.verified_jumpups == 0
        and #instructor.verified_drops == 0
        and next(instructor.verified_drop_edges) == nil,
    "changed instructor-map portal metadata never receives verified movement edges"
)

print("shortcut catalog tests ok")
