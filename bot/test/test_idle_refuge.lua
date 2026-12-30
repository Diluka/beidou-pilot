package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local graph = require("lib.movement.graph")
local terrain = require("lib.terrain")

-- 训练场 8 号绳中部的 in00 会换图，避险时不能把这根绳当中转或停留点。
local data = {
    navigation = dofile("bot/test/fixtures/map_104040000.lua"),
    portals = {
        { index = 7, name = "in00", type = 3, x = 958, y = -851, target_map_id = 104040001 },
        { index = 15, name = "st01", type = 1, x = 1058, y = -695, target_map_id = 999999999 },
    },
}
local options = { start_x = 1062, current_attributes = true, allow_overhead_drop = true, allow_walkoff_drop = true }
assert(terrain.plan(graph.build(data, 104040000), 19, 23, options), "普通导航不改动")
local safe = graph.build(data, 104040000, true)
assert(not terrain.plan(safe, 19, 23, options), "避险不能经跨图绳去上层")
assert(terrain.plan(safe, 19, 20, options), "邻层无跨图风险仍可用")
print("idle refuge graph tests passed")
