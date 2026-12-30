local refuge = require("lib.refuge")

-- 地面怪的出生平台、步行或下落可达平台与独立高台不能视为同等风险。
local graph = {
    model = {stand_height = 40, drop_min = 10, drop_max = 65},
    platforms = {
        {index = 1, left = 0, right = 100, segments = {0, 100, 0, 0}},
        {index = 2, left = 110, right = 200, segments = {110, 200, 20, 20}},
        {index = 3, left = 230, right = 350, segments = {230, 350, -80, -80}},
        {index = 4, left = 400, right = 500, segments = {400, 500, 0, 0}},
    },
    candidates = {walk = {1, 4, 100, 400, 0}},
}
assert(refuge.ranged_risk(graph, {{x = 900, y = 900}}, {}) == nil)
local spawns = {{x = 40, y = 0}}
local risk = assert(refuge.ranged_risk(graph, spawns, {}))
assert(risk[1] == 3 and risk[2] == 2 and risk[3] == 1 and risk[4] == 2)
risk = assert(refuge.ranged_risk(graph, spawns, {{active = true, platform = 1}, {active = false, platform = 3}}))
assert(risk[1] == nil and risk[3] == 1)
assert(refuge.ranged_risk(graph, spawns, {{active = true}}) == nil)

graph.ropes = {
    {index = 1, x = 100, y1 = 0, y2 = 120, platforms = {2, 0, 1, 120}},
    {index = 2, x = 10, y1 = 0, y2 = 80, platforms = {1, 0}},
    {index = 3, x = 30, y1 = 0, y2 = 120, platforms = {1, 120}},
}
local ropes, candidates = refuge.rope_candidates(graph, {}, 50, {})
assert(#ropes == 1 and ropes[1].index == 1 and ropes[1].y == 60 and candidates[1].exit_platform == 2)
assert(#refuge.rope_candidates(graph, {{x = 100, y = 60}}, 50, {}) == 0)
assert(#refuge.rope_candidates(graph, {}, 50, {["rope:1"] = true}) == 0)
