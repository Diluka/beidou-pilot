package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local refuge = require("legacy.lib.refuge")
local terrain = require("lib.terrain")
local original_plan = terrain.plan
local calls, selected_platform_index, selected_rope_index = {}, nil, nil
terrain.plan = function(_, from, to, options)
    assert(
        options.speed == 25 and options.max_jump_height == 20,
        "refuge planning must honor the observed character movement model"
    )
    calls[#calls + 1] = {
        from = from,
        to = to,
        platforms = options and options.target_platforms,
        ropes = options and options.rope_targets,
    }
    if options and options.rope_targets then
        local selected = options.rope_targets[1]
        for _, candidate in ipairs(options.rope_targets) do
            if candidate.index == selected_rope_index then
                selected = candidate
                break
            end
        end
        return {
            {
                kind = "rope_climb",
                from = from,
                to = 9,
                x = 100,
                destination = 100,
                rise = -40,
                rope_index = selected.index,
                target_y = selected.y,
            },
        },
            nil,
            selected.index
    end
    if options.target_platforms then
        local selected = selected_platform_index
        if selected == nil or not options.target_platforms[selected] then
            selected = options.target_platforms[2] and 2 or options.target_platforms[4] and 4
        end
        if selected then
            return { { kind = "jumpup", from = from, to = selected, x = 80, destination = 120, rise = -50 } },
                nil,
                selected
        end
    end
    return nil, "no_path"
end

local graph = {
    model = { stand_height = 70, drop_min = 4, drop_max = 65 },
    platforms = {
        { index = 1, left = 0, right = 100, segments = { 0, 100, 100, 100 } },
        { index = 2, left = 100, right = 200, segments = { 100, 200, 50, 50 } },
        { index = 3, left = 0, right = 100, segments = { 0, 100, 150, 150 } },
        { index = 4, left = -100, right = 0, segments = { -100, 0, 50, 50 } },
    },
    ropes = { { index = 1, x = 100, y1 = 0, y2 = 120, platforms = { 2, 0, 1, 120 } } },
}
local ctx = { game = { character = { movement = { max_speed = 25, max_jump_height = 20 } } } }
local world = {
    character = { x = 20, y = 100, platform = 1, on_ground = true },
    mobs = { { object_id = 1, template_id = 100, x = 30, y = 100, platform = 1, active = true } },
}

local target, reason = refuge.find(ctx, world, graph, { allow_rope = false })
assert(
    target and reason == nil and target.kind == "platform" and target.platform == 2 and #target.path == 1,
    "unsafe current platform must choose a reachable safe platform"
)

selected_platform_index, calls = 4, {}
local preferred_platform = { kind = "platform", platform = 2, path = { { kind = "jumpup" } } }
target = assert(refuge.find(ctx, world, graph, { allow_rope = true, preferred = preferred_platform }))
assert(
    target == preferred_platform and #calls == 0,
    "an active safe platform refuge must stay committed without replanning toward a cheaper alternative"
)
selected_platform_index = nil

calls = {}
world.mobs = { { object_id = 2, template_id = 101, x = 20, y = 150, platform = 3, active = true } }
target = assert(refuge.find(ctx, world, graph, { allow_rope = false }))
assert(target.platform == 1 and #target.path == 0, "an already safe platform must hold without moving")

world.mobs = { { object_id = 3, x = 300, y = 300, active = true } }
target, reason = refuge.find(ctx, world, graph, { allow_rope = true, rope_clearance = 50 })
assert(
    target
        and reason == nil
        and target.kind == "rope"
        and target.rope == 1
        and target.exit_platform == 2
        and target.y == 60
        and #target.path == 1,
    "unlocated monsters must close platform safety and allow a clear rope fallback"
)

graph.ropes[2] = { index = 2, x = 30, y1 = 0, y2 = 120, platforms = { 2, 0, 1, 120 } }
selected_rope_index, calls = 1, {}
target = assert(refuge.find(ctx, world, graph, { allow_rope = true, rope_clearance = 50 }))
assert(
    target.rope == 1 and #calls == 1 and #calls[1].ropes == 2,
    "one multi-target rope search must fall back from a nearer unreachable rope to a reachable rope"
)

world.mobs = { { object_id = 5, x = 20, y = 150, platform = 3, active = true } }
selected_rope_index, calls = 2, {}
local preferred_rope = { kind = "rope", rope = 1, path = { { kind = "rope_climb" } } }
target = assert(refuge.find(ctx, world, graph, {
    allow_rope = true,
    rope_clearance = 50,
    preferred = preferred_rope,
}))
assert(
    target == preferred_rope and #calls == 0,
    "an active clear rope refuge must stay committed without replanning toward a cheaper alternative"
)

world.mobs, calls = { { object_id = 4, x = 100, y = 60, platform = 1, active = true } }, {}
target = assert(refuge.find(ctx, world, graph, {
    allow_rope = true,
    rope_clearance = 50,
    preferred = preferred_rope,
}))
assert(
    target.kind == "platform" and target.platform == 2 and #calls == 1 and calls[1].platforms[2],
    "a threatened committed rope must immediately fall back to a safe platform"
)
graph.ropes[2], selected_rope_index = nil, nil
world.mobs = { { object_id = 3, x = 300, y = 300, active = true } }

local missing, reason = refuge.find(ctx, world, graph, { allow_rope = false })
assert(missing == nil and reason == "monster_unlocated", "unknown monster platforms must not be treated as safe")

graph.ropes[1].y2 = 80
graph.ropes[1].platforms = { 2, 0, 1, 80 }
missing, reason = refuge.find(ctx, world, graph, { allow_rope = true, rope_clearance = 50 })
assert(missing == nil and reason == "monster_unlocated", "short ropes must not be selected as refuge")

graph.ropes[1].y2 = 120
graph.ropes[1].platforms = { 1, 120 }
missing, reason = refuge.find(ctx, world, graph, { allow_rope = true, rope_clearance = 50 })
assert(missing == nil and reason == "monster_unlocated", "a refuge rope must have a verified top platform exit")

world.mobs = {}
missing, reason = refuge.find(ctx, world, graph, {})
assert(missing == nil and reason == "not_wild", "empty monster observations are not a field refuge request")

local ranked = {
    model = {stand_height = 40, drop_min = 10, drop_max = 65},
    platforms = {
        {index = 1, left = 0, right = 100, segments = {0, 100, 0, 0}},
        {index = 2, left = 110, right = 200, segments = {110, 200, 20, 20}},
        {index = 3, left = 230, right = 350, segments = {230, 350, -80, -80}},
        {index = 4, left = 400, right = 500, segments = {400, 500, 0, 0}},
    },
    candidates = {walk = {1, 4, 100, 400, 0}},
}
assert(refuge.ranged_risk(ranked, {{x = 900, y = 900}}, {}) == nil,
    "an unlocated spawn cannot establish safety")
local spawns = {{x = 40, y = 0}}
local risk = assert(refuge.ranged_risk(ranked, spawns, {}))
assert(risk[1] == 3 and risk[2] == 2 and risk[3] == 1 and risk[4] == 2,
    "cleared spawn, walk/drop reachable, and isolated platforms have different ranks")
risk = assert(refuge.ranged_risk(ranked, spawns, {{active = true, platform = 1}, {active = false, platform = 3}}))
assert(risk[1] == nil and risk[3] == 1, "only unoccupied platforms remain candidates")

terrain.plan = original_plan
local captured = dofile("bot/test/fixtures/map_102000000.lua")
local real_graph = assert(terrain.build(captured.navigation))
local platform = real_graph.platforms[125]
local x = (platform.left + platform.right) / 2
local started = os.clock()
target = assert(refuge.find({ game = { character = { movement = { max_speed = 125, max_jump_height = 77.00625 } } } }, {
    character = { x = x, y = platform.segments[3], platform = 125, on_ground = true },
    mobs = { { object_id = 99, template_id = 100, x = x, y = platform.segments[3], platform = 125, active = true } },
}, real_graph, { allow_rope = false }))
local elapsed = os.clock() - started
assert(
    target.kind == "platform" and elapsed < 0.75,
    string.format("large-map platform refuge must use one multi-target search, elapsed=%.3fs", elapsed)
)
local platform_elapsed = elapsed
started = os.clock()
target = assert(refuge.find({ game = { character = { movement = { max_speed = 125, max_jump_height = 77.00625 } } } }, {
    character = { x = x, y = platform.segments[3], platform = 125, on_ground = true },
    mobs = { { object_id = 100, template_id = 101, x = 1000000, y = 1000000, active = true } },
}, real_graph, { allow_rope = true, rope_clearance = 50 }))
elapsed = os.clock() - started
assert(
    target.kind == "rope" and elapsed < 0.75,
    string.format("large-map rope refuge must use one multi-target search, elapsed=%.3fs", elapsed)
)
print(string.format("refuge tests passed: large platform %.1fms rope %.1fms", platform_elapsed * 1000, elapsed * 1000))
