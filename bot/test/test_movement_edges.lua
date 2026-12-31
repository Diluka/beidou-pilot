package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local edges = require("lib.movement.edges")
local terrain = require("lib.terrain")

local fixture = dofile("bot/test/fixtures/map_100000000.lua")
local graph = assert(terrain.build(fixture.navigation))

local function plan_edge(from, to)
    local list, reason = terrain.plan(graph, from, to)
    assert(list and #list > 0, "plan " .. from .. "->" .. to .. " unavailable: " .. tostring(reason))
    return list[1]
end

local edge = plan_edge(15, 20)
assert(edge.kind == "horizontal_jump" and type(edge.directional_launch) == "table")
assert(plan_edge(20, 24).kind == "jumpup")
assert(plan_edge(15, 17).kind == "drop")
assert(plan_edge(15, 29).kind == "downjump")

-- 执行区间偏移：offset 改变助跑起点，但仍限制在 corridor 内。
local state = edges.new(edge, graph, {x = 4205, y = 124, on_ground = true}, 0, {offset = 12})
local contract = edge.directional_launch
assert(state.runup_start == contract.start_x + 12, "offset should move the runup start")
state = edges.new(edge, graph, {x = 4205, y = 124, on_ground = true}, 0, {offset = 1000})
assert(state.runup_start <= contract.corridor_right - 8, "offset must stay inside the corridor")

-- 射手村的水平起跳区允许静止方向跳。上坡时地面速度投影不同，不能照用平地横移估计。
local motion = {speed = 125, jump = 77.00625}
local hop = assert(terrain.plan(graph, 15, 20, {speed = motion.speed, max_jump_height = motion.jump}))[1]
assert(edges.new(hop, graph, {}, 0, {motion = motion}).mode == "short")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.terrain_left, nav.terrain_right, nav.ropes, nav.walls = -10, 400, {}, {}
for k in pairs(nav.candidates) do nav.candidates[k] = {} end
nav.platforms = {
    {index = 1, left = 0, right = 200, open_left = true, open_right = true, segments = {0, 200, 150, 0}},
    {index = 2, left = 238, right = 360, open_left = true, open_right = true, segments = {238, 360, -6, -6}},
}
local slope = assert(terrain.build(nav))
motion.speed = 175
local uphill = assert(terrain.plan(slope, 1, 2, {speed = motion.speed, max_jump_height = motion.jump}))[1]
assert(uphill.x == 192 and uphill.destination == 246)
assert(edges.new(uphill, slope, {}, 0, {motion = motion}).mode == "runup")

print("movement M2 edge tests passed")
