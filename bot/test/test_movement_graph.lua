package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local graph = require("lib.movement.graph")
local terrain = require("lib.terrain")

local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms, nav.walls, nav.ropes, nav.terrain_right = {}, {}, {}, 1800
for i, y in ipairs({100, -300, -700}) do
    nav.platforms[i] = {index = i, left = 0, right = 1800, open_left = false, open_right = false,
        segments = {0, 1800, y, y}}
end
for kind in pairs(nav.candidates) do nav.candidates[kind] = {} end
local function build(change)
    local a = {index=3, name="near", type=1, x=100, y=95, target_map_id=730, target_name="far"}
    local b = {index=2, name="far", type=1, x=100, y=-300, target_map_id=999999999, target_name=""}
    local portals = {b, a}
    if change then change(a, b, portals) end
    return assert(graph.build({navigation=nav, portals=portals}, 730))
end

local first = build()
assert(#first.shortcuts == 1 and first.shortcuts[1].from == 1 and first.shortcuts[1].to == 2)
assert(not terrain.plan(first, 1, 3), "a landing marker does not imply a return or onward edge")
local chain = build(function(_, b, portals)
    b.target_map_id, b.target_name = 730, "third"
    portals[3] = {index=0, name="third", type=1, x=100, y=-700}
end)
assert(#terrain.plan(chain, 1, 3) == 2)
local arrivals = terrain.arrivals(chain, {speed=100})(1, 100)
assert(math.abs(arrivals[3][1].eta - 1.4) < 0.001, "include time between portal presses")
assert(not terrain.arrivals(chain, {blocked={["2:3:portal"]=true}})(1, 100)[3])

-- 相同起止平台的第二扇门仍能到达，不把一次未确认的传送扩大为整个平台对不可达。
local parallel = build(function(_, b, ps)
    ps[3] = {index=7, name="side", type=2, x=450, y=100, target_map_id=730, target_name=b.name}
end)
local avoid = {blocked={[first.shortcuts[1].shortcut_id]=true}, speed=100}
assert(terrain.plan(parallel, 1, 2, avoid)[1].name == "side")
assert(terrain.arrivals(parallel, avoid)(1, 100)[2][1].eta == 3.7)

-- 静态中心可用，但行走停在右侧时还落在另一扇跨图门的窗口内。
local close = build(function(_, _, portals)
    portals[3] = {index=4, name="cross", type=2, x=130, y=95, target_map_id=42, target_name="sp"}
end)
assert(graph.can_enter(close, close.shortcuts[1], {x=100, y=100}))
assert(not graph.can_enter(close, close.shortcuts[1], {x=110, y=100}))
for _, change in ipairs({
    function(a) a.target_map_id = 731 end,
    function(a) a.target_name = "absent" end,
    function(a) a.type = 3 end,
    function(a) a.script = "event" end,
    function(a) a.malformed = true end,
    function(a, b) b.script = "quest" end,
    function(a, b) b.index = a.index end,
    function(a, b) b.x = nil end,
    function(a, b) b.y = -500 end,
    function(a, b, ps) ps[3] = {name=b.name, index=4, malformed=true} end,
    function(a, b, ps) ps[3] = {name="exit", index=4, x=a.x, y=a.y, type=2, target_map_id=42} end,
}) do
    assert(#build(change).shortcuts == 0)
end

local wide = build(function(_, b) b.x, b.y = 1700, 100 end)
local function route(x, goal)
    return assert(terrain.plan(wide, 1, 1, {speed=100, start_x=x, goal_x={[1]=goal}}))
end
assert(route(90, 1680)[1].kind == "portal")
assert(#route(90, 120) == 0 and #route(1680, 90) == 0, "walk directly for nearby or reverse travel")

local via = build(function(_, b, ps)
    b.x, b.target_map_id, b.target_name = 900, 730, "return"
    ps[3] = {index=8, name="return", type=1, x=1700, y=100}
end)
local back = assert(terrain.plan(via, 1, 1, {start_x=100, goal_x={[1]=1680}}))
assert(#back == 2 and back[1].to == 2 and back[2].to == 1, "compare chained travel back to the same floor")

-- 起步到绳子的 1400 像素只计一次，否则执行寻路会舍近求远，和选场的预计耗时不一致。
nav.terrain_right = 4200
for _, p in ipairs(nav.platforms) do p.right, p.segments[2] = 4200, 4200 end
nav.ropes = {{index=1, x=1500, y1=-300, y2=75, platforms={2,-300}}}
local rope = build(function(a, b) a.x, b.x = 3000, 1550 end)
local climb = assert(terrain.plan(rope, 1, 2, {speed=125, start_x=100, goal_x={[2]=1500}}))
assert(climb[1].kind == "rope_grab", "walking to the rope and climbing is faster than the distant door")
print("scene portal graph ok")
