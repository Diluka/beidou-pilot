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

print("movement M2 edge tests passed")
