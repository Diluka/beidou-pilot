package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local idle = require("legacy.lib.idle")
local dependencies = {}
for index = 1, math.huge do
    local name, value = debug.getupvalue(idle.step, index)
    if name == nil then break end
    dependencies[name] = value
end
local refuge, combat = assert(dependencies.refuge), assert(dependencies.combat)
local movement, io_module = assert(dependencies.move), assert(dependencies.io_module)
local saved_find, saved_combat = refuge.find, combat.step
local saved_set, saved_step, saved_stop, saved_event, saved_game =
    movement.set_path, movement.step, movement.stop, io_module.event, game
local events, combat_calls, paths, stops = {}, {}, {}, 0
io_module.event = function(_, kind, data)
    events[#events + 1] = { kind = kind, data = data }
    return true
end
combat.step = function(_, _, mob, _, options)
    combat_calls[#combat_calls + 1] = { mob = mob, options = options }
    return mob and "running" or "failed", mob and "attacking" or "target_unavailable"
end
movement.set_path = function(mover, path)
    paths[#paths + 1] = path
    mover.status, mover.edges, mover.index = "running", path, 1
    return true
end
movement.stop = function(mover)
    stops = stops + 1
    mover.status = "done"
end

local function setup()
    events, combat_calls, paths, stops = {}, {}, {}, 0
    local player_calls = {}
    local ctx = {
        tick = { time = 0, index = 1 },
        state = { bot = { behavior_kind = "idle", config = { idle_threat_radius = 180, idle_rope_clearance = 50 } } },
        game = {
            character = { action_idle = true },
            player = {
                move = function(direction)
                    player_calls[#player_calls + 1] = direction or "stop"
                    return true
                end,
                skill = function(skill)
                    player_calls[#player_calls + 1] = skill and "skill" or "skill_stop"
                    return true
                end,
            },
        },
    }
    local world = {
        map_id = 1,
        scene_generation = 1,
        now = 0,
        character = { x = 0, y = 100, platform = 1, on_ground = true, hp = 100, max_hp = 100 },
        monsters_known = true,
        monsters_complete = true,
        mobs = { { object_id = 7, template_id = 100, x = 40, y = 100, platform = 1, active = true } },
    }
    local mover = { status = "done" }
    local function ensure()
        if not ctx.state.mover then ctx.state.mover = mover end
        return ctx.state.mover
    end
    game = ctx.game
    return ctx, world, mover, ensure, player_calls
end

local ctx, world, mover, ensure = setup()
refuge.find = function(_, observed)
    assert(observed.character.platform == 1)
    return {
        kind = "platform",
        platform = 2,
        x = 100,
        y = 50,
        path = { { kind = "jumpup", from = 1, to = 2, x = 0, destination = 100, rise = -50 } },
    }
end
local status, reason = idle.step(ctx, world, {}, ensure)
assert(
    status == "running" and reason == "seeking_refuge" and #paths == 1 and #combat_calls == 0,
    "idle must keep moving toward refuge instead of stopping to fight"
)

movement.step = function() return "failed", "landing_mismatch" end
world.character.x, world.character.y, world.character.platform = 220, 150, 3
world.now, ctx.tick.time = 1, 1
refuge.find = function(_, observed)
    assert(observed.character.platform == 3, "displacement recovery must replan from the new landing platform")
    return {
        kind = "platform",
        platform = 2,
        x = 260,
        y = 80,
        path = { { kind = "walk", from = 3, to = 2, x = 220, destination = 260, rise = 0 } },
    }
end
status, reason = idle.step(ctx, world, {}, ensure)
assert(
    status == "running"
        and reason == "seeking_refuge"
        and #paths == 2
        and ctx.state.idle_guard.target.from_platform == 3
        and ctx.state.idle_guard.target.platform == 2,
    "knockback must discard the stale route even when the best refuge key stays unchanged"
)
local recovered = false
for _, event in ipairs(events) do
    if event.kind == "idle/recover" and event.data.reason == "refuge_displaced" then recovered = true end
end
assert(recovered, "displacement recovery must publish its reason: " .. table.concat(
    (function()
        local values = {}
        for _, event in ipairs(events) do
            values[#values + 1] = event.kind .. ":" .. tostring(event.data.reason)
        end
        return values
    end)(),
    ","
))

ctx, world, mover, ensure = setup()
local stable_scans = 0
refuge.find = function(_, _, _, options)
    stable_scans = stable_scans + 1
    if stable_scans > 1 then
        assert(
            options.preferred and options.preferred.kind == "platform" and options.preferred.platform == 2,
            "an active refuge must be passed back to planning as the preferred target"
        )
    end
    return {
        kind = "platform",
        platform = 2,
        x = 100,
        y = 50,
        path = { { kind = "jumpup", from = 1, to = 2, x = 0, destination = 100, rise = -50 } },
    }
end
movement.step = function() return "running", "jumping" end
idle.step(ctx, world, {}, ensure)
for _, now in ipairs({ 1, 2, 3, 11 }) do
    world.now, ctx.tick.time = now, now
    status, reason = idle.step(ctx, world, {}, ensure)
end
local changed = false
for _, event in ipairs(events) do
    if event.kind == "idle/recover" and event.data.reason == "refuge_changed" then changed = true end
end
assert(
    status == "running"
        and reason == "jumping"
        and stable_scans == 5
        and #paths == 1
        and stops == 0
        and ctx.state.idle_guard.target.platform == 2
        and not changed,
    "a still-safe active refuge must keep its mover instead of restarting toward an alternate target"
)

ctx, world, mover, ensure = setup()
local scans = 0
refuge.find = function(_, _, _, options)
    scans = scans + 1
    if scans > 1 then assert(options.preferred and options.preferred.platform == 2) end
    local platform = scans == 1 and 2 or 3
    return {
        kind = "platform",
        platform = platform,
        x = platform * 100,
        y = 50,
        path = { { kind = "jumpup", from = 1, to = platform, x = 0, destination = platform * 100, rise = -50 } },
    }
end
idle.step(ctx, world, {}, ensure)
world.now, ctx.tick.time = 1, 1
world.mobs[#world.mobs + 1] = { object_id = 8, template_id = 101, x = 200, y = 50, platform = 2, active = true }
status, reason = idle.step(ctx, world, {}, ensure)
assert(
    status == "running"
        and reason == "seeking_refuge"
        and #paths == 2
        and stops == 1
        and ctx.state.idle_guard.target.platform == 3
        and #combat_calls == 0,
    "a newly polluted target platform must replan at the next grounded boundary without fighting"
)

ctx, world, mover, ensure = setup()
refuge.find = function() return nil, "no_refuge" end
movement.step = function() return "running" end
status, reason = idle.step(ctx, world, {}, ensure)
assert(
    status == "running"
        and reason == "attacking"
        and #combat_calls == 1
        and combat_calls[1].mob.object_id == 7
        and combat_calls[1].options.defensive == true,
    "without a refuge, an in-range same-platform threat must use defensive combat"
)
ctx.game.character.action_idle = false
ctx.state.idle_guard = nil
combat_calls = {}
status, reason = idle.step(ctx, world, {}, ensure)
assert(status == "waiting" and #combat_calls == 0, "busy characters must not start a defensive attack")

ctx, world, mover, ensure = setup()
local rope_target = {
    kind = "rope",
    rope = 9,
    exit_platform = 2,
    exit_y = 0,
    x = 100,
    y = 60,
    path = {
        {
            kind = "rope_climb",
            from = 1,
            to = 8,
            x = 100,
            destination = 100,
            rise = -40,
            rope_index = 9,
            target_y = 60,
        },
    },
}
local finds = 0
refuge.find = function(_, observed)
    finds = finds + 1
    if finds == 1 then return rope_target end
    assert(observed.character.platform == 3, "a fall from rope must replan from the landing platform")
    return {
        kind = "platform",
        platform = 4,
        x = 240,
        y = 100,
        path = { { kind = "walk", from = 3, to = 4, x = 200, destination = 240, rise = 0 } },
    }
end
idle.step(ctx, world, {}, ensure)
movement.step = function(active)
    active.status, active.on_rope, active.rope_index = "done", true, 9
    return "done"
end
world.character.x, world.character.y, world.character.platform, world.character.on_ground = 100, 60, nil, false
world.now, ctx.tick.time = 1, 1
status, reason = idle.step(ctx, world, {}, ensure)
assert(
    status == "waiting" and reason == "safe_rope" and ctx.state.idle_guard.refuge.rope == 9,
    "confirmed rope attachment must become a refuge"
)
world.mobs[1].x, world.mobs[1].y = 100, 60
world.now, ctx.tick.time = 2, 2
status, reason = idle.step(ctx, world, {}, ensure)
assert(
    status == "running"
        and reason == "leaving_rope"
        and ctx.state.idle_rope_exit
        and ctx.state.idle_rope_exit.reason == "rope_threatened",
    "a monster entering rope clearance must invalidate the shelter and delegate a bounded climb exit"
)
mover.on_rope = false
world.character.x, world.character.y, world.character.platform, world.character.on_ground = 200, 100, 3, true
world.now, ctx.tick.time = 3, 3
movement.step = function() return "running" end
status, reason = idle.step(ctx, world, {}, ensure)
assert(
    status == "running" and reason == "seeking_refuge" and ctx.state.idle_guard.target.from_platform == 3,
    "after being knocked off a rope idle must return to the nearest refuge"
)

ctx, world, mover, ensure = setup()
world.mobs = nil
local find_called = false
refuge.find = function() find_called = true end
status, reason = idle.step(ctx, world, {}, ensure)
assert(
    status == "waiting" and reason == "monster_observation_unavailable" and not find_called,
    "unknown monster observations must fail closed"
)

ctx, world, mover, ensure = setup()
refuge.find = function() return nil, "no_refuge" end
status, reason = idle.step(ctx, world, {}, ensure, { refuge_only = true })
assert(
    status == "waiting" and reason == "no_refuge" and #combat_calls == 0,
    "refuge-only idle must report no_refuge without falling back to defensive combat"
)

ctx, world, mover, ensure = setup()
ctx.state.idle_guard = {
    scope = "1:1",
    ignored = {},
    failed = {},
    next_scan = 0,
    action = "combat",
    target = 7,
    combat_platform = 1,
}
refuge.find = function() return nil, "terrain_unavailable" end
status, reason = idle.step(ctx, world, {}, ensure, { refuge_only = true })
assert(
    status == "waiting"
        and reason == "terrain_unavailable"
        and #combat_calls == 1
        and combat_calls[1].mob == nil
        and ctx.state.idle_guard.action == nil,
    "refuge-only idle must withdraw an existing defense and preserve the refuge failure reason"
)

ctx, world, mover, ensure = setup()
local target = {
    kind = "platform",
    platform = 2,
    x = 100,
    y = 50,
    path = { { kind = "jumpup", from = 1, to = 2, x = 0, destination = 100, rise = -50 } },
}
refuge.find = function() return target end
status, reason = idle.step(ctx, world, {}, ensure, { refuge_only = true })
assert(status == "running" and reason == "seeking_refuge")
local moved_with_incomplete_observation = false
movement.step = function()
    moved_with_incomplete_observation = true
    return "running", "jumping"
end
world.monsters_complete = false
world.now, ctx.tick.time = 1, 1
status, reason = idle.step(ctx, world, {}, ensure, { refuge_only = true })
assert(
    status == "waiting"
        and reason == "monster_observation_unavailable"
        and stops == 1
        and not moved_with_incomplete_observation
        and ctx.state.idle_guard == nil,
    "an incomplete monster observation must stop an active refuge route before movement"
)

ctx, world, mover, ensure = setup()
refuge.find = function() return target end
idle.step(ctx, world, {}, ensure, { refuge_only = true })
world.mobs[1].x = nil
world.now, ctx.tick.time = 1, 1
status, reason = idle.step(ctx, world, {}, ensure, { refuge_only = true })
assert(
    status == "waiting" and reason == "monster_observation_unavailable" and stops == 1,
    "an active monster without a position must stop refuge movement instead of looking clear"
)

ctx, world, mover, ensure = setup()
refuge.find = function(_, _, _, options)
    if options.preferred then assert(options.preferred.platform == 2) end
    return target
end
movement.step = function() return "running", "jumping" end
idle.step(ctx, world, {}, ensure, { refuge_only = true })
world.now, ctx.tick.time = 0.5, 0.5
status, reason = idle.step(ctx, world, {}, ensure, { refuge_only = true })
assert(
    status == "running" and reason == "seeking_refuge",
    "refuge-only movement must expose its stable seeking_refuge reason"
)

ctx, world, mover, ensure = setup()
refuge.find = function()
    return { kind = "platform", platform = 1, x = 0, y = 100, path = {} }
end
status, reason = idle.step(ctx, world, {}, ensure, { refuge_only = true })
assert(status == "waiting" and reason == "safe_platform", "an established refuge must report safe_platform")

ctx, world, mover, ensure = setup()
world.mobs = {}
find_called = false
refuge.find = function() find_called = true end
status, reason = idle.step(ctx, world, {}, ensure, { refuge_only = true })
assert(
    status == "waiting" and reason == "clear" and not find_called,
    "a complete empty monster observation must report clear without refuge planning"
)

ctx, world, mover, ensure = setup()
ctx.state.mover = mover
mover.on_rope, mover.rope_index = true, 9
ctx.state.idle_guard = {
    scope = "1:1",
    ignored = {},
    failed = {},
    next_scan = 1,
    refuge = { kind = "rope", rope = 9, x = 100, y = 60 },
}
world.character.x, world.character.y, world.character.platform, world.character.on_ground = 100, 60, nil, false
world.mobs[1].x, world.mobs[1].y = 300, 100
status, reason = idle.step(ctx, world, {}, ensure, { refuge_only = true })
assert(status == "waiting" and reason == "safe_rope", "an established rope refuge must report safe_rope")

refuge.find, combat.step = saved_find, saved_combat
movement.set_path, movement.step, movement.stop = saved_set, saved_step, saved_stop
io_module.event, game = saved_event, saved_game
