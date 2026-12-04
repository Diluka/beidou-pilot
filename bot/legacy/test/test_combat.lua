package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local combat = require("legacy.lib.combat")
local movement = require("lib.move")
local combat_io
for index = 1, math.huge do
    local name, value = debug.getupvalue(combat.step, index)
    if name == nil then break end
    if name == "io_module" then combat_io = value; break end
end
assert(combat_io, "combat must retain the event module")
local original_set_path, original_step, original_stop = movement.set_path, movement.step, movement.stop
local original_event = combat_io.event
local edges, calls, events = {}, {}, {}
local can_set_path = true
movement.set_path = function(mover, path)
    edges[#edges + 1] = path[1]
    if not can_set_path then return false, "no_path" end
    mover.status = "running"
    return true
end
movement.step = function(mover)
    calls[#calls + 1] = "move_step"
    return "running"
end
local test_player
movement.stop = function(mover)
    calls[#calls + 1] = "move_stop"
    if test_player then test_player.move(nil) end
    mover.status = "done"
end
combat_io.event = function(_, kind, data)
    events[#events + 1] = {kind = kind, data = data}
    return true
end

local function entity(id, x, platform, overrides)
    local result = {
        object_id = id, template_id = 1000 + id, x = x, y = 0,
        platform = platform, active = true, hp_percent = 100,
    }
    for key, value in pairs(overrides or {}) do result[key] = value end
    return result
end
local function make_world()
    return {
        map_id = 7, scene_generation = 1,
        character = {x = 0, y = 0, platform = 1, mp = 20},
        owner = {present = true, x = 0, y = 0},
        mobs = {},
    }
end
local world = make_world()
world.mobs = {
    entity(9, 40, 1),
    entity(3, 40, 1),
    entity(1, 310, 2),
    entity(2, 301, 1),
    entity(4, 10, 1, {active = false}),
    entity(5, 10, 1, {template_id = ""}),
}
assert(combat.select(world, {}).object_id == 3, "selection must filter invalid targets and break distance ties by object_id")
assert(combat.select(world, {exclude = {3}}).object_id == 9, "excluded target must not be selected")
world.owner = {present = false}
world.mobs = {entity(1, 200, 1), entity(2, 201, 1)}
assert(combat.select(world, {}).object_id == 1, "without owner, self range includes 200px")
world.mobs = {entity(2, 201, 1)}
assert(combat.select(world, {}) == nil, "without owner, targets beyond 200px must be ignored")
assert(combat.select(world, {hunt = true}).object_id == 2, "hunt selects visible targets beyond assist range")
world.owner = {present = true, x = 0, y = 0}
world.mobs = {entity(1, 300, 1), entity(2, 301, 1)}
assert(combat.select(world, {}).object_id == 1, "owner range includes 300px")
world.owner.x = nil
assert(combat.select(world, {}) == nil, "present owner with unavailable position cannot establish its range")

local function player_context()
    calls, edges = {}, {}
    test_player = {
        move = function(direction)
            calls[#calls + 1] = direction == nil and "move_nil" or "move_" .. direction
            return true
        end,
        skill = function(skill_id)
            calls[#calls + 1] = skill_id == nil and "skill_nil" or "skill_" .. skill_id
            return true
        end,
        attack = function() calls[#calls + 1] = "attack"; return true end,
        stop = function() error("combat must not call player.stop") end,
    }
    local context = {tick = {time = 0, index = 1, script_id = "combat-test"}, state = {},
        game = {player = test_player, character = {action_idle = true}}}
    test_player.status = function() return {slots = {attack = context.attack_slot or {}}} end
    return context
end
local function mover()
    return {status = "done"}
end

world = make_world()
world.owner = {present = false}
world.character.x = 0
local target = entity(7, 90, 1)
world.mobs = {target}
local ctx, path_mover = player_context(), mover()
local status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "running" and reason == "approaching" and #edges == 1)
assert(edges[1].kind == "walk" and edges[1].from == 1 and edges[1].to == 1
    and edges[1].x == 0 and edges[1].destination == 90 and edges[1].rise == 0,
    "approach must ask mover for a same-platform walk edge")
world.character.x = 40
path_mover.status = "done"
ctx.tick.time = 1
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "running" and reason == "facing" and calls[#calls] == "move_right")
ctx.tick.time = 1.1
world.config = {attack_mode = "skill", attack_skill_id = 123, min_range = 0}
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "running" and reason == "attacking" and calls[#calls - 1] == "move_nil"
    and calls[#calls] == "skill_123", "face for one tick, then keep the configured skill input")
ctx.tick.time = 2
combat.step(ctx, world, target, path_mover)
local skill_submissions = 0
for _, call in ipairs(calls) do if call == "skill_123" then skill_submissions = skill_submissions + 1 end end
assert(calls[#calls] == "move_nil" and skill_submissions == 1,
    "held skill must not be resubmitted every tick")
world.character.mp = 9
ctx.tick.time = 2.1
combat.step(ctx, world, target, path_mover)
assert(calls[#calls] == "attack", "low MP must use normal attack")
world.mobs = {}
assert(combat.select(world, {}) == nil and calls[#calls] == "skill_nil",
    "when selection has no target, the prior combat input must be withdrawn")
world.mobs = {target}
world.character.mp = 20
assert(combat.select(world, {}) == target, "a reappearing eligible target can be selected again")
ctx.tick.time = 2.2
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "running" and reason == "facing" and calls[#calls] == "move_right",
    "reselected target must restart facing after prior action cleanup")
ctx.tick.time = 2.3
combat.step(ctx, world, target, path_mover)
assert(calls[#calls] == "skill_123", "reselected target must restart its attack action")
world.mobs = {}
assert(combat.select(world, {}) == nil and calls[#calls] == "skill_nil",
    "when selection has no target, the prior combat input must be withdrawn")
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "done" and reason == "killed" and calls[#calls - 1] == "move_nil"
    and calls[#calls] == "skill_nil", "vanished target must finish and clear the action slot")

local function fresh_step(target_x, owner_x)
    world = make_world()
    world.character.mp = 0
    world.owner = {present = owner_x ~= nil, x = owner_x or 0, y = 0}
    local current = entity(11, target_x, 1)
    world.mobs = {current}
    ctx, path_mover = player_context(), mover()
    return current
end

target = fresh_step(50, 0)
world.mobs = {entity(12, 50, 2)}
status, reason = combat.step(ctx, world, world.mobs[1], path_mover)
assert(status == "failed" and reason == "no_path" and calls[#calls] == "skill_nil")

target = fresh_step(50, 0)
ctx.state.bot = { behavior_kind = "hunt"}
target.platform = nil
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "failed" and reason == "target_platform_unreachable")
target.platform = 1
assert(combat.select(world, {hunt = true, context = ctx}) == nil,
    "a transient platform mismatch must briefly abandon the target")
ctx.tick.time = 10
assert(combat.select(world, {hunt = true, context = ctx}) == target,
    "a transient platform mismatch must become eligible again after the retry window")

target = fresh_step(100, 0)
world.owner.x = -301
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "failed" and reason == "leash_exceeded" and calls[#calls] == "skill_nil")

target = fresh_step(50, 0)
combat.step(ctx, world, target, path_mover)
ctx.tick.time = 15
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "failed" and reason == "timeout" and calls[#calls] == "skill_nil")

target = fresh_step(50, nil)
world.owner = {present = false}
ctx.tick.time = 0
combat.step(ctx, world, target, path_mover)
ctx.tick.time = 3
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "running" and reason == "reposition" and edges[#edges].kind == "walk"
    and edges[#edges].from == edges[#edges].to and edges[#edges].destination == 80,
    "three seconds without HP progress must trigger one same-platform reposition")
ctx.tick.time = 6
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "failed" and reason == "no_progress" and events[#events].kind == "combat_no_progress"
    and calls[#calls] == "skill_nil", "a second no-progress interval must abandon, emit an event, and clear actions")
assert(combat.select(world, {}) == nil, "abandoned target must not be immediately selected again")
world.scene_generation = 2
assert(combat.select(world, {}).object_id == target.object_id, "abandonment is scoped to the current scene")

target = fresh_step(90, nil)
can_set_path = false
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "failed" and reason == "no_path" and calls[#calls] == "skill_nil",
    "a mover that cannot set the same-platform edge must fail cleanly")
can_set_path = true

world = make_world()
world.map_id = 30
world.owner = {present = true, x = 0, y = 0}
local locked_a, closer_b = entity(30, 40, 1), entity(31, 10, 1)
world.mobs = {locked_a}
ctx, path_mover = player_context(), mover()
assert(combat.select(world, {}) == locked_a)
combat.step(ctx, world, locked_a, path_mover)
world.mobs = {closer_b, locked_a}
assert(combat.select(world, {}) == locked_a,
    "a valid locked object_id must not be displaced by a closer target")
world.mobs = {closer_b}
assert(combat.select(world, {}) == closer_b, "a disappeared lock must release and select the next target")

world = make_world()
world.map_id = 31
world.owner = {present = true, x = 0, y = 0}
locked_a, closer_b = entity(32, 40, 1), entity(33, 520, 1)
world.mobs = {locked_a}
ctx, path_mover = player_context(), mover()
assert(combat.select(world, {}) == locked_a)
combat.step(ctx, world, locked_a, path_mover)
world.mobs = {locked_a, closer_b}
world.owner.x = 500
assert(combat.select(world, {}) == closer_b, "a lock beyond the owner leash must be released")

world = make_world()
world.map_id = 32
world.owner = {present = true, x = 0, y = 0}
locked_a, closer_b = entity(34, 40, 1), entity(35, 10, 1)
world.mobs = {locked_a}
ctx, path_mover = player_context(), mover()
assert(combat.select(world, {}) == locked_a)
combat.step(ctx, world, locked_a, path_mover)
world.mobs = {locked_a, closer_b}
locked_a.active = false
status, reason = combat.step(ctx, world, locked_a, path_mover)
assert(status == "done" and reason == "killed" and combat.select(world, {}) == closer_b,
    "step completion must clear the lock before selecting another target")

world = make_world()
world.map_id = 33
world.owner = {present = true, x = 0, y = 0}
locked_a, closer_b = entity(36, 40, 1), entity(37, 10, 1)
world.mobs = {locked_a}
ctx, path_mover = player_context(), mover()
assert(combat.select(world, {}) == locked_a)
combat.step(ctx, world, locked_a, path_mover)
world.mobs = {locked_a, closer_b}
locked_a.platform = 2
status, reason = combat.step(ctx, world, locked_a, path_mover)
assert(status == "failed" and reason == "no_path" and combat.select(world, {}) == closer_b,
    "step failure must clear the lock before selecting another target")

-- 远程/技能：有效射程 = 弓弩基础射程 110 + 已学「远程箭」（3000002）每级 15。
local function ranged_fixture(object_id, target_x, config, skills, complete)
    world = make_world()
    world.owner = {present = false}
    world.config = config
    local current = entity(object_id, target_x, 1)
    world.mobs = {current}
    ctx, path_mover = player_context(), mover()
    ctx.game.character = {skills = skills or {}, skills_complete = complete ~= false, action_idle = true}
    ctx.state.graph = {platforms = {{left = -200, right = 200}}, walls = {}, model = {stand_height = 40}}
    return current
end

local target_in_base = ranged_fixture(40, 100, {attack_mode = "ranged"})
status, reason = combat.step(ctx, world, target_in_base, path_mover)
assert(status == "running" and reason == "facing" and #edges == 0,
    "a target inside the 110px base range must stop and face instead of approaching")
ctx.tick.time = 0.1
status, reason = combat.step(ctx, world, target_in_base, path_mover)
assert(status == "running" and reason == "attacking" and calls[#calls] == "attack",
    "a target inside the base range must be attacked without a skill")

local target_mid = ranged_fixture(41, 150, {attack_mode = "ranged"})
status, reason = combat.step(ctx, world, target_mid, path_mover)
assert(status == "running" and reason == "approaching" and #edges == 1
    and edges[1].destination == 150, "a target beyond the base range must be approached")
local fired = false
for _, call in ipairs(calls) do
    if call == "attack" or call:match("^skill_%d+$") then fired = true end
end
assert(not fired, "no attack may be issued while the target is out of range")

local target_far = ranged_fixture(42, 200, {attack_mode = "ranged"})
status, reason = combat.step(ctx, world, target_far, path_mover)
assert(status == "running" and reason == "approaching" and #edges == 1,
    "the old 200px default must no longer be used as a base range")

local learned = {["3000002"] = {level = 4}}
local target_partial = ranged_fixture(43, 180, {attack_mode = "ranged"}, learned)
status, reason = combat.step(ctx, world, target_partial, path_mover)
assert(status == "running" and reason == "approaching",
    "4/8 ranged skill levels add 60px, so 180px is still out of range")

learned = {["3000002"] = {level = 8}}
local target_learned = ranged_fixture(44, 200, {attack_mode = "ranged"}, learned)
status, reason = combat.step(ctx, world, target_learned, path_mover)
assert(status == "running" and reason == "facing",
    "8/8 ranged skill levels add 120px, so 200px is inside the effective range")
ctx.tick.time = 0.1
status, reason = combat.step(ctx, world, target_learned, path_mover)
assert(status == "running" and reason == "attacking" and calls[#calls] == "attack",
    "a learned ranged skill must raise the attack range")

local target_fallback = ranged_fixture(45, 200,
    {attack_mode = "ranged", ranged_skill_level = 8}, nil, false)
status, reason = combat.step(ctx, world, target_fallback, path_mover)
assert(status == "running" and reason == "facing",
    "when the skill list is unreadable the configured skill level must be used")
ctx.tick.time = 0.1
status, reason = combat.step(ctx, world, target_fallback, path_mover)
assert(status == "running" and reason == "attacking" and calls[#calls] == "attack")

local target_close = ranged_fixture(46, 40, {attack_mode = "ranged"})
status, reason = combat.step(ctx, world, target_close, path_mover)
assert(status == "running" and reason == "retreating" and edges[1].destination == -30,
    "a close target must trigger a bounded retreat through the mover")

local blocked = ranged_fixture(146, 40, {attack_mode = "ranged"})
world.map_id = 146
ctx.state.graph.platforms[1].left = -10
world.character.hp, world.character.max_hp = 20, 100
ctx.state.bot = { behavior_kind = "hunt", config = world.config}
world.now = 0
assert(combat.select(world, {hunt = true}) == blocked)
status, reason = combat.step(ctx, world, blocked, path_mover)
assert(status == "failed" and reason == "retreat_blocked")
local event = events[#events]
assert(event.kind == "combat/retreat_blocked" and event.data.reason == "insufficient_space"
    and event.data.platform == 1 and event.data.retreat_distance == 10 and event.data.target_distance == 40)
for _, call in ipairs(calls) do assert(call ~= "attack" and not call:match("^skill_%d+$")) end
local alternative_blocked = entity(149, 100, 1)
world.mobs = {blocked, alternative_blocked}
assert(combat.select(world, {hunt = true}) == alternative_blocked, "blocked target must yield immediately")
world.mobs = {blocked}
world.now = 9
assert(combat.select(world, {hunt = true}) == nil, "cooldown must suppress the target")
world.now = 10
assert(combat.select(world, {hunt = true}) == blocked, "target must be eligible after cooldown")

local wall_target = ranged_fixture(147, 40, {attack_mode = "ranged"})
ctx.state.graph.walls = {-15, -40, 0}
status, reason = combat.step(ctx, world, wall_target, path_mover)
assert(status == "failed" and reason == "retreat_blocked" and events[#events].data.retreat_distance == 15)

local narrow_target = ranged_fixture(148, 80, {attack_mode = "ranged"})
ctx.state.bot = { behavior_kind = "hunt", config = world.config}
ctx.state.graph.platforms[1] = {left = -50, right = 50}
status, reason = combat.step(ctx, world, narrow_target, path_mover)
assert(status == "failed" and reason == "narrow_platform", "hunt must not attack a narrow platform")
for _, call in ipairs(calls) do assert(call ~= "attack" and not call:match("^skill_%d+$")) end

local target_edge = ranged_fixture(47, 65, {attack_mode = "ranged"})
status, reason = combat.step(ctx, world, target_edge, path_mover)
assert(status == "running" and reason == "facing" and calls[#calls] == "move_right",
    "65px is inside range with the 60px min range and must not retreat")

local target_mp = ranged_fixture(48, 100,
    {attack_mode = "skill", attack_skill_id = 3001004, skill_mp_cost = 10})
world.character.mp = 5
status, reason = combat.step(ctx, world, target_mp, path_mover)
assert(status == "running" and reason == "facing")
ctx.tick.time = 0.1
status, reason = combat.step(ctx, world, target_mp, path_mover)
assert(status == "running" and reason == "attacking" and calls[#calls] == "attack",
    "insufficient MP must fall back to a normal attack")
world.character.mp = 20
ctx.tick.time = 0.2
status, reason = combat.step(ctx, world, target_mp, path_mover)
assert(status == "running" and reason == "attacking" and calls[#calls] == "skill_3001004",
    "restored MP must switch the skill mode back to the skill")

learned = {["3000002"] = {level = 8}}
local target_skill_range = ranged_fixture(49, 200,
    {attack_mode = "skill", attack_skill_id = 3001004}, learned)
status, reason = combat.step(ctx, world, target_skill_range, path_mover)
assert(status == "running" and reason == "facing")
ctx.tick.time = 0.1
status, reason = combat.step(ctx, world, target_skill_range, path_mover)
assert(status == "running" and reason == "attacking" and calls[#calls] == "skill_3001004",
    "skill mode must use the same skill-derived range")

-- Safe cross-platform attacks are selected by geometry and occupancy, not class.
local function platform(index, left, right, y)
    return {index = index, left = left, right = right, segments = {left, right, y, y}}
end
local function perch_fixture(config)
    world = make_world()
    world.map_id = 155
    world.scene_generation = (ctx.tick.time or 0) + 20
    world.character.on_ground, world.owner.present, world.monsters_complete = true, false, true
    world.mobs = {entity(200, 90, 2, {y = 20})}
    ctx, path_mover = player_context(), mover()
    ctx.state.bot = { behavior_kind = "hunt", config = config}
    ctx.state.graph = {platforms = {platform(1, -120, 50, 0), platform(2, 24, 220, 20)}, walls = {},
        candidates = {}, model = {stand_height = 40, drop_min = 30, drop_max = 60}}
    ctx.scene = {terrain = {monster_spawns = {{x = 90, y = 20}}}}
    return {hunt = true, config = config, graph = ctx.state.graph, context = ctx}
end
local opts = perch_fixture({attack_mode = "ranged"})
local chosen, perch = combat.select(world, opts)
assert(chosen == world.mobs[1] and perch.risk == 1 and perch.spot.platform == 1)
assert(events[#events].kind == "combat/perch" and events[#events].data.target_platform == 2)
ctx.game.world = {facing = "Right"}
status, reason = combat.step(ctx, world, chosen, path_mover, {perch = perch})
assert(status == "running" and reason == "attacking" and calls[#calls] == "attack" and #edges == 0)
world.mobs[1].x = 200
assert(combat.select(world, opts) == nil and calls[#calls] == "skill_nil",
    "out-of-range targets must release the attack instead of pursuing")
ctx.game.character.skills = {["3000002"] = {level = 8}}
assert(combat.select(world, opts) == chosen, "learned range must be used on the first selection")

opts = perch_fixture({attack_mode = "skill", attack_skill_id = 123, min_range = 0, attack_range = 60})
chosen = world.mobs[1]
chosen.x = 42
local _, short_perch = combat.select(world, opts)
assert(short_perch and short_perch.spot.platform == 1, "short-range skills can attack a nearby platform")
ctx.game.world = {facing = "Right"}
status, reason = combat.step(ctx, world, chosen, path_mover, {perch = short_perch})
assert(reason == "attacking" and calls[#calls] == "skill_123")
world.mobs[2] = entity(201, 35, 1)
local next_mob, next_perch = combat.select(world, opts)
assert(next_mob == world.mobs[2] and next_perch == nil and calls[#calls] == "skill_nil",
    "an intruder must invalidate the spot before ordinary combat resumes")

opts = perch_fixture({attack_mode = "ranged"})
opts.graph.platforms[2] = platform(2, 60, 220, 0)
world.mobs[1].y, ctx.scene.terrain.monster_spawns[1].y = 0, 0
opts.graph.walls = {50, 0, 60, 60, 0, 60}
chosen, perch = combat.select(world, opts)
assert(chosen == world.mobs[1] and perch and perch.spot.platform == 1,
    "walls descending from equal-height ledges do not block the above-ground shot")

for _, case in ipairs({
    {name = "out of range", x = 200}, {name = "vertical difference", y = 45},
    {name = "wall", walls = {30, -40, 20}}, {name = "edge", left = -10},
    {name = "unknown threats", threats = {entity(202, 10, nil)}},
}) do
    opts = perch_fixture({attack_mode = "ranged"})
    world.mobs[1].x, world.mobs[1].y = case.x or 90, case.y or 20
    opts.graph.walls, opts.threats = case.walls or {}, case.threats
    opts.graph.platforms[1].left = case.left or -120
    assert(combat.select(world, opts) == nil, case.name .. " must not produce a safe shot")
end

local terrain = require("lib.terrain")
local original_plan = terrain.plan

opts = perch_fixture({attack_mode = "ranged"})
world.character.x = -60
chosen, perch = combat.select(world, opts)
assert(chosen == world.mobs[1] and perch.spot.platform == 1)
status, reason = combat.step(ctx, world, chosen, path_mover, {perch = perch})
assert(reason == "moving_to_perch" and #edges == 1 and edges[1].from == 1 and edges[1].to == 1,
    "move into range without leaving the safe platform")
for _, call in ipairs(calls) do assert(call ~= "attack", "do not shoot before reaching range") end
world.character.x, path_mover.status = edges[1].destination, "done"
ctx.game.world = {facing = "Right"}
assert(select(2, combat.step(ctx, world, chosen, path_mover, {perch = perch})) == "attacking")
world.monsters_complete = false
assert(combat.select(world, opts) == nil and calls[#calls] == "skill_nil",
    "partial monster visibility invalidates the safety assessment")

opts = perch_fixture({attack_mode = "ranged"})
opts.graph.platforms[1] = platform(1, -140, 40, 0)
opts.graph.platforms[3] = platform(3, -30, 65, -20)
ctx.scene.terrain.monster_spawns[2] = {x = -100, y = 0}
world.mobs[2] = entity(203, 0, 3, {y = -20})
chosen, perch = combat.select(world, opts)
assert(chosen == world.mobs[1] and perch.risk == 3 and perch.spot.platform == 1)
ctx.game.world = {facing = "Right"}
assert(select(2, combat.step(ctx, world, chosen, path_mover, {perch = perch})) == "attacking")
world.mobs[2].active = false
local route = {{kind = "jumpup", from = 1, to = 3, x = 0, destination = 10, rise = 20}}
terrain.plan = function(_, from, _, options)
    assert(from == 1 and options.target_platforms[3] == 1 and not options.target_platforms[1])
    assert(options.drop_policy == "conservative")
    return route, nil, 3
end
chosen, perch = combat.select(world, opts)
assert(chosen == world.mobs[1] and perch.risk == 1 and perch.spot.platform == 3,
    "prefer a reachable isolated platform over a recently cleared spawn platform")
assert(select(2, combat.step(ctx, world, chosen, path_mover, {perch = perch})) == "moving_to_perch")
assert(edges[1] == route[1])
world.character.platform, world.character.x, world.character.y = 3, 15, -20
local _, still_planned = combat.select(world, opts)
assert(still_planned == perch and select(2, combat.step(ctx, world, chosen, path_mover, {perch = perch})) == "moving_to_perch",
    "do not interrupt the remaining navigation edge to fire")
path_mover.status, ctx.game.world = "done", {facing = "Right"}
assert(select(2, combat.step(ctx, world, chosen, path_mover, {perch = perch})) == "attacking")
assert(calls[#calls] == "attack" and #edges == 1)

-- Ordinary cross-platform pursuit uses the same mover and keeps the target locked.
local planned = 0
terrain.plan = function(graph, from, to)
    assert(graph == ctx.state.graph and from == 1 and to == 2)
    planned = planned + 1
    return {{kind = "jumpup", from = 1, to = 2, x = 0, destination = 30, rise = 40}}
end
world = make_world()
world.map_id = 100
world.owner = {present = false}
target = entity(100, 30, 2)
world.mobs = {target}
ctx, path_mover = player_context(), mover()
ctx.state.graph = {}
assert(combat.select(world, {}) == target, "cross-platform target must be selectable")
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "running" and planned == 1 and edges[1].to == 2,
    "cross-platform pursuit must plan and submit a route")
world.mobs = {entity(101, 5, 1), target}
assert(combat.select(world, {}) == target, "cross-platform lock must survive closer same-platform mobs")
world.character.platform = 2
calls = {}
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "running" and calls[1] == "move_step" and #calls == 1,
    "reaching the target platform must not interrupt an unfinished transition")
movement.step = function(mover)
    calls[#calls + 1] = "move_step"
    mover.status = "done"
    return "done"
end
calls = {}
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "running" and reason == "facing" and calls[1] == "move_step",
    "combat may resume after the transition completes")
movement.step = function(mover)
    calls[#calls + 1] = "move_step"
    return "running"
end

world = make_world()
world.map_id = 101
world.owner = {present = false}
target = entity(102, 20, 2)
local alternative = entity(103, 50, 1)
world.mobs = {target, alternative}
ctx, path_mover = player_context(), mover()
ctx.state.graph = {}
terrain.plan = function() return nil, "no_path" end
assert(combat.select(world, {}) == target)
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "failed" and reason == "no_path")
assert(combat.select(world, {}) == alternative, "unreachable target must be skipped in favor of the next one")
terrain.plan = original_plan

for _, busy in ipairs({"attacking", "action_idle"}) do
    target = fresh_step(50, nil)
    world.map_id = busy == "attacking" and 102 or 103
    ctx.game.character = {attacking = busy == "attacking", action_idle = busy ~= "action_idle"}
    status, reason = combat.step(ctx, world, target, path_mover)
    assert(status == "running" and reason == "action_busy")
    for _, call in ipairs(calls) do
        assert(call == "move_nil" or call == "skill_nil" or call == "move_stop",
            "attack animation must not submit directional movement or another attack")
    end
end

local function rejected_action(config, action, expected_reason)
    world = make_world()
    world.map_id = world.map_id + action
    world.owner = {present = false}
    world.config = config
    world.character.x, world.character.platform, world.character.mp = 0, 1, 20
    target = entity(480 + action, config.attack_mode == "melee" and 40 or 100, 1)
    world.mobs = {target}
    ctx, path_mover = player_context(), mover()
    if action == 1 then
        test_player.attack = function() calls[#calls + 1] = "attack_rejected"; return false, "slot_busy" end
    else
        test_player.skill = function(skill_id)
            calls[#calls + 1] = skill_id == nil and "skill_nil" or "skill_rejected"
            if skill_id ~= nil then return false, "cooldown" end
            return true
        end
    end
    status, reason = combat.step(ctx, world, target, path_mover)
    if status == "running" and reason == "facing" then
        ctx.tick.time = 0.1
        status, reason = combat.step(ctx, world, target, path_mover)
    end
    assert(status == "failed" and reason == expected_reason,
        "native attack and skill rejections must propagate as combat_action_* failures")
end

rejected_action({attack_mode = "ranged"}, 1, "combat_action_slot_busy")
rejected_action({attack_mode = "melee", attack_skill_id = 123, skill_mp_cost = 10}, 1,
    "combat_action_slot_busy")
rejected_action({attack_mode = "skill", attack_skill_id = 123, skill_mp_cost = 10}, 2,
    "combat_action_cooldown")

world = make_world()
world.owner = {present = false}
world.character.x, world.character.platform = 0, 1
target = entity(500, 90, 1)
world.mobs = {target}
ctx, path_mover = player_context(), mover()
status, reason = combat.step(ctx, world, target, path_mover, {defensive = true})
assert(status == "failed" and reason == "defense_out_of_range" and #edges == 0,
    "defensive combat must not approach an out-of-range target")

target = entity(501, 40, 2)
world.mobs = {target}
ctx, path_mover = player_context(), mover()
status, reason = combat.step(ctx, world, target, path_mover, {defensive = true})
assert(status == "failed" and reason == "defense_out_of_range" and #edges == 0,
    "defensive combat must not pursue across platforms")

target = entity(502, 40, 1)
world.mobs = {target}
ctx, path_mover = player_context(), mover()
ctx.game.world = {facing = "Left"}
status, reason = combat.step(ctx, world, target, path_mover, {defensive = true})
assert(status == "failed" and reason == "defense_wrong_facing" and calls[1] ~= "move_right",
    "defensive combat must not use directional movement just to turn")
assert(combat.select(world, {hunt = true}).object_id == 502,
    "a temporary idle facing mismatch must not permanently abandon the target for hunt")

ctx, path_mover = player_context(), mover()
ctx.game.world = {facing = "Right"}
combat.step(ctx, world, target, path_mover, {defensive = true})
ctx.tick.time = 0.1
combat.step(ctx, world, target, path_mover, {defensive = true})
ctx.game.world.facing, ctx.tick.time = "Left", 0.2
status, reason = combat.step(ctx, world, target, path_mover, {defensive = true})
assert(status == "failed" and reason == "defense_wrong_facing" and calls[#calls] ~= "move_right",
    "defensive combat must revalidate observed facing on every tick")

ctx, path_mover = player_context(), mover()
ctx.game.world = {facing = "Right"}
combat.step(ctx, world, target, path_mover, {defensive = true})
ctx.tick.time = 0.1
combat.step(ctx, world, target, path_mover, {defensive = true})
edges = {}
ctx.tick.time = 3.1
status, reason = combat.step(ctx, world, target, path_mover, {defensive = true})
assert(status == "failed" and reason == "defense_no_progress" and #edges == 0,
    "defensive combat must not reposition after unconfirmed progress")

local function claw_case(target_x, mode)
    world = make_world()
    world.owner = {present = false}
    world.character.on_ground = true
    world.config = {attack_mode = mode or "skill", attack_skill_id = 4001344, skill_mp_cost = 8}
    target = entity(550, target_x, 1)
    world.mobs = {target}
    ctx, path_mover = player_context(), mover()
    ctx.state.graph = {platforms = {{left = -100, right = 100, segments = {-100, 100, 0, 0}}}}
    ctx.game.world = {facing = "Right"}
    ctx.game.inventory = {status = "ok", equipped = {{slot = -11, item_id = 1472000}}}
    test_player.jump = function(held)
        calls[#calls + 1] = held == false and "jump_off" or "jump_on"
        return true
    end
end

claw_case(90)
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "attacking" and calls[#calls] == "skill_4001344", "a clear distant target uses a ground throw")
target.x = 45
ctx.game.character.action_idle = false
ctx.tick.time = 0.1
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "action_busy" and calls[#calls - 1] == "skill_nil", "a closing target clears held attack even while busy")
ctx.game.character.action_idle = true
ctx.tick.time = 0.2
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_launching" and calls[#calls] == "jump_on" and #edges == 0)
ctx.tick.time = 0.21
local count = #calls
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_launching" and #calls == count, "setting jump is not evidence of takeoff")
world.character.on_ground, world.character.platform, world.character.y = false, nil, -13
ctx.tick.time = 0.23
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_airborne" and calls[#calls] == "jump_on", "a low first sample must not throw")
world.character.y, ctx.tick.time = -20, 0.24
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_attacking" and calls[#calls - 1] == "jump_on" and calls[#calls] == "skill_4001344",
    "a rising sample can throw without a foot platform and without interrupting the native jump key")
ctx.attack_slot = {session_id = "combat-test", feedback_session_id = "combat-test", reason = "native_skill_pending"}
ctx.tick.time = 0.27
count = #calls
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_airborne" and #calls == count, "a safe airborne pulse must survive pending dispatch")
ctx.attack_slot.reason, ctx.attack_slot.dispatched = "native_skill_admitted", true
ctx.tick.time = 0.30
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_airborne" and calls[#calls - 1] == "skill_nil" and calls[#calls] == "jump_off",
    "dispatch allows both the attack pulse and the stable jump key to be withdrawn")
world.character.on_ground, world.character.platform, world.character.y = true, 1, 0
ctx.tick.time = 0.7
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_landed" and not ctx.state.combat.star_jump and calls[#calls] == "jump_off")
combat.step(ctx, world, nil, path_mover)

claw_case(4)
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "retreating" and edges[1].destination < 0 and calls[#calls] == "move_step",
    "an overlapping target needs actual horizontal spacing, not a jump in place")
combat.step(ctx, world, nil, path_mover)

claw_case(4)
ctx.game.world.facing = "Left"
world.mobs[2] = entity(551, -80, 1)
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "retreat_shooting" and calls[#calls - 1] == "move_step" and calls[#calls] == "skill_4001344",
    "retreat keeps walking and may fire at a clear target on the retreat side")
ctx.attack_slot = {session_id = "combat-test", feedback_session_id = "combat-test", reason = "native_skill_pending"}
ctx.tick.time = 0.04
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "retreating" and calls[#calls] == "move_step" and ctx.state.combat.pulse_at,
    "a safe retreat pulse waits for dispatch while continuing to move")
ctx.attack_slot.reason, ctx.attack_slot.dispatched = "native_skill_rejected", true
ctx.tick.time = 0.08
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "retreating" and calls[#calls] == "skill_nil" and not ctx.state.combat.pulse_at,
    "a native rejection ends the pulse without replaying the same retreat shot")
combat.step(ctx, world, nil, path_mover)

claw_case(4)
ctx.game.world.facing = "Left"
world.mobs[2], world.mobs[3] = entity(551, -80, 1), entity(552, -12, 1)
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "retreating" and calls[#calls] == "move_step", "a second close mob blocks ground fire on the retreat side")
combat.step(ctx, world, nil, path_mover)

claw_case(45, "ranged")
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_launching")
world.character.on_ground, world.character.platform, world.character.y = false, nil, -22
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_attacking" and calls[#calls] == "attack", "a claw can also throw plain stars from the air")
world.mobs = {}
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "done" and calls[#calls - 1] == "skill_nil" and calls[#calls] == "jump_off",
    "an invalidated airborne target releases both slots")

claw_case(45)
status, reason = combat.step(ctx, world, target, path_mover)
assert(reason == "jump_launching")
ctx.tick.time = 0.4
status, reason = combat.step(ctx, world, target, path_mover)
assert(status == "failed" and reason == "no_progress" and calls[#calls] == "jump_off",
    "unconfirmed takeoff times out without a ground punch")

claw_case(48)
world.monsters_complete = true
ctx.game.character.physics = {velocity = {x = 84, y = 0}}
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_wait_brake" and calls[#calls] == "move_nil",
    "do not carry a facing tap's momentum toward a close monster")
ctx.game.character.physics.velocity.x = 0
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_launching")
world.character.on_ground, world.character.platform, world.character.y = false, nil, -27
ctx.game.character.physics = {velocity = {x = 0, y = -435}}
ctx.tick.time = 0.06
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_attacking")
ctx.attack_slot = {session_id = "combat-test", feedback_session_id = "combat-test", reason = "native_skill_pending"}
ctx.tick.time = 0.08
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_airborne" and calls[#calls] == "skill_4001344",
    "do not turn before the native shot has been dispatched")
ctx.attack_slot.reason, ctx.attack_slot.dispatched, ctx.attack_slot.input_skill_id = "native_skill_admitted", true, 4001344
ctx.game.character.action_idle = false
ctx.tick.time = 0.10
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_steering" and calls[#calls] == "move_left",
    "a clear landing strip allows movement away even during the attack animation")
world.mobs[2] = entity(556, -45, 1)
ctx.tick.time = 0.14
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_airborne" and calls[#calls] == "move_nil",
    "release the held direction when a monster enters the landing strip")
world.mobs[2] = nil
world.character.x, ctx.tick.time = -78, 0.18
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_airborne" and calls[#calls] == "move_nil",
    "do not steer toward a platform edge")
world.character.x, ctx.tick.time = -10, 0.22
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_steering" and calls[#calls] == "move_left")
world.character.on_ground, world.character.platform, world.character.y = true, 1, 0
ctx.tick.time = 0.75
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_landed" and calls[#calls] == "move_nil",
    "landing clears the combat-owned horizontal input")
combat.step(ctx, world, nil, path_mover)

claw_case(45)
world.monsters_complete = true
ctx.state.graph = {platforms = {{left = -180, right = 180, segments = {-180, 180, 0, 0}}}}
ctx.game.character.physics = {velocity = {x = 0, y = 0}}
ctx.game.character.movement = {model = "v17_normal_continuous_v1", max_speed = 125, max_jump_height = 77}
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_building_space" and calls[#calls] == "move_left")
ctx.game.world.facing, ctx.game.character.physics.velocity.x, ctx.tick.time = "Left", -125, 0.1
assert(select(2, combat.step(ctx, world, target, path_mover)) == "facing" and calls[#calls] == "move_right")
ctx.game.world.facing, ctx.game.character.physics.velocity.x, ctx.tick.time = "Right", -83, 0.13
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_launching" and calls[#calls] == "jump_on",
    "safe takeoff retains retreat velocity while facing the monster")
combat.step(ctx, world, nil, path_mover)

claw_case(45)
world.monsters_complete = true
ctx.state.graph = {platforms = {{left = -180, right = 180, segments = {-180, 180, 0, 0}}}}
ctx.game.character.physics = {velocity = {x = 0, y = 0}}
ctx.game.character.movement = {model = "v17_normal_continuous_v1", max_speed = 125, max_jump_height = 77}
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_building_space")
ctx.state.graph.walls = {-90, -120, 0}
ctx.game.character.physics.velocity.x, ctx.tick.time = -83, 0.1
assert(select(2, combat.step(ctx, world, target, path_mover)) == "jump_wait_brake" and calls[#calls] == "move_nil",
    "ground braking prevents carrying momentum into a subsequently blocked landing strip")
combat.step(ctx, world, nil, path_mover)
ctx.game.character.movement = nil

movement.set_path, movement.step, movement.stop = original_set_path, original_step, original_stop
combat_io.event = original_event
print("combat tests passed")
