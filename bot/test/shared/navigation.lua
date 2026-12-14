local refuge = require("lib.refuge")
local move = require("lib.move")
local target = require("lib.target")
local terrain = require("lib.terrain")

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

-- 任务目标使用模板号定位，后续只追踪已选的对象；换图或落点变化时不盲走。
local fixture = dofile("bot/test/fixtures/synthetic.lua")
local state = {bot_root = "test-role", bot = {target = "npc:12101"}, graph = assert(terrain.build(fixture.navigation))}
local actor = {x = 5, y = 100, on_ground = true, platform = 1, movement = {max_speed = 125, max_jump_height = 75}}
local npc = {object_id = 42, template_id = 12101.0, x = 95, y = 100}
local direction
local ctx = {
    state = state, tick = {time = 0, index = 1}, scene = {instance_id = "client"},
    game = {
        character = actor,
        player = {
            move = function(value) direction = value; return true end,
            jump = function(held) assert(held == false); return true end,
        },
        scene = {npcs = {{object_id = 12101, template_id = 999, x = 7, y = 100}, npc}},
    },
}
local original_game = game
game = ctx.game
local world = {now = 0, character = actor, map_id = fixture.map_id, scene_generation = 1}
local nav = {map_id = fixture.map_id, generation = 1, instance_id = "client", started = 0,
    interaction_distance = 40, drop_policy = "conservative"}
local function step()
    return target.step(ctx, world, nav, "npc", "12101", function()
        assert(not state.mover, "目标未变化时复用已确定的站位")
        state.mover = move.new(state.graph)
        return state.mover
    end)
end
assert(step() == "moving" and direction == "right" and nav.object_id == 42)
ctx.tick.index, ctx.tick.time, world.now = 2, 0.1, 0.1
assert(step() == "moving")
npc.object_id = 43
assert(select(2, step()) == "target_disappeared")
npc.object_id, npc.x = 42, 90
assert(select(2, step()) == "target_position_changed")
npc.x, actor.x = 95, 80
world.scene_generation = 2
assert(select(2, step()) == "scene_changed")
world.scene_generation = 1
actor.on_ground = false
assert(step() ~= "arrived", "空中经过交互范围不算到达")
actor.on_ground = true
assert(step() == "arrived")
move.stop(state.mover)
assert(direction == nil)
game = original_game
