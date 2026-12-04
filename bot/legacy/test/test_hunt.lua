package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local io_module = require("lib.io")
local saved_poll, saved_publish, saved_event, saved_game = io_module.poll, io_module.publish, io_module.event, game
local events, inputs = {}, {}
io_module.poll = function() return {} end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events + 1] = {kind = kind, data = data}; return true end
local ctx = {
    tick = {time = 0}, state = {bot = { behavior_kind = "hunt", config = {}}},
    scene = {terrain = {status = "available", navigation = dofile("bot/test/fixtures/synthetic.lua").navigation}},
    game = {
        character = {x = 50, y = 100, on_ground = true, hp = 50, max_hp = 50, mp = 10, max_mp = 10, action_idle = true},
        world = {ready = true, map_id = 102000000, scene_generation = 1},
        scene = {players = {}, mobs = {}, drops = {}}, inventory = {items = {}},
        player = {status = function() return {slots = {item = {}}, held = {}} end,
            move = function(direction) inputs[#inputs + 1] = direction or "stop"; return true end,
            jump = function(held) assert(held == false); return true end,
            skill = function() return true end},
    },
}
game = ctx.game
-- R5：hunt 相位由插件主机会话执行；本段用共享相位夹具直接驱动 hunt_phase，
-- 保留原来的巡逻/战斗/击退/watchdog 行为契约。
local phase_frame = dofile("bot/legacy/test/fixtures/phase_frame.lua")
local function hunt_tick(context) phase_frame.hunt(context) end
hunt_tick(ctx)
local patrol_count = 0
for _, event in ipairs(events) do if event.kind == "hunt/patrol" then patrol_count = patrol_count + 1 end end
assert(ctx.state.hunt_action == "patrol" and ctx.state.hunt_patrol and ctx.state.hunt_patrol.target,
    "empty hunt selects a patrol target")
local combat = require("legacy.lib.combat")
local saved_select, saved_combat_step = combat.select, combat.step
local mob = {object_id = 900, template_id = 1000, x = 60, y = 100, platform = 1, active = true}
combat.select = function() return mob end
combat.step = function() return "failed", "retreat_blocked" end
ctx.state.hunt_action = "combat"
ctx.state.hunt_last_platform = 1
ctx.state.hunt_patrol = {scope = "102000000:1", visited = {}, skipped = {}, attempts = {}, index = 1,
    fallback_until = math.huge}
ctx.tick.time = 1
hunt_tick(ctx)
assert(ctx.state.hunt_action == nil and ctx.state.hunt_patrol == nil,
    "failed combat must clear action and fallback immediately")
combat.step = function(_, _, _, mover)
    mover.status, mover.index = "failed", 1
    mover.edges = {{kind="portal", from=1.0, to=2.0, x=7, shortcut_id="verified"}}
    return "failed", "portal_timeout"
end
ctx.state.hunt_action = "combat"
ctx.tick.time = 1.5
hunt_tick(ctx)
assert(ctx.state.blocked["1:2:portal"] and not ctx.state.blocked["1:2"],
    "combat portal failure blocks only the portal edge before another target can retry it")
ctx.state.hunt_action, ctx.state.hunt_patrol, ctx.state.hunt_idle = nil, nil, nil
combat.select = function() return nil end
ctx.tick.time = 2
hunt_tick(ctx)
assert(ctx.state.hunt_action == "patrol" and ctx.state.hunt_patrol.target,
    "next tick after failed combat must plan patrol")
ctx.state.hunt_action = "combat"
ctx.state.hunt_patrol.fallback_until = math.huge
ctx.game.character.x, ctx.game.character.y = 130, 80
ctx.tick.time = 3
hunt_tick(ctx)
local recovered = false
for _, e in ipairs(events) do
    if e.kind == "hunt/recover" and e.data.reason == "platform_changed" and e.data.from == 1 and e.data.to == 2 then
        recovered = true
    end
end
assert(recovered and ctx.state.hunt_patrol and ctx.state.hunt_patrol.order[1] == 2
    and not ctx.state.hunt_patrol.fallback_until, "knockback must rebuild patrol on the landed platform")
ctx.state.hunt_patrol.fallback_until = math.huge
ctx.tick.time = 4
hunt_tick(ctx)
ctx.tick.time = 14
hunt_tick(ctx)
local stalled = false
for _, e in ipairs(events) do if e.kind == "hunt/stalled" and e.data.platform == 2 then stalled = true end end
assert(stalled and not ctx.state.hunt_patrol.fallback_until, "idle watchdog must clear stale fallback")
combat.select, combat.step = saved_select, saved_combat_step
-- Exercise the real resident wiring rather than counting raw native dispatch as a hit.
ctx.state.hunt_action, ctx.state.hunt_patrol, ctx.state.hunt_idle, ctx.state.hunt_last_platform = nil, nil, nil, nil
ctx.state.mover = assert(require("lib.move").new(ctx.state.graph))
ctx.state.bot.config = {attack_mode = "skill", attack_skill_id = 2001005, skill_mp_cost = 20}
ctx.game.world.facing = "Right"
ctx.game.inventory = {status = "ok", checksums_valid = true, items = {}, equipped = {{slot = -11, item_id = 1372005}}}
ctx.game.scene.monsters = {{object_id = 999, template_id = 1000, x = 95, y = 100, active = true,
    attack_rect = {left = 85, top = 60, right = 115, bottom = 101}}}
local attack_inputs = {}
ctx.game.player.skill = function(id) attack_inputs[#attack_inputs + 1] = id or "off"; return true end
ctx.game.character.x, ctx.game.character.y, ctx.game.character.mp = 50, 100, 100
ctx.game.character.magic_origin_is_caster = true
ctx.game.character.skills = {["2001005"] = {level = 20}}
ctx.tick.time = 15
assert(hunt_tick(ctx) == nil and attack_inputs[#attack_inputs] == 2001005,
    "a near monster's real box overlaps Magic Claw; no 60px retreat")
ctx.game.character.mp = 19
ctx.game.player.attack = function() error("unobserved melee fallback must not fire") end
ctx.tick.time = 15.1
hunt_tick(ctx)
assert(attack_inputs[#attack_inputs] == "off" and not ctx.state.combat,
    "MP fallback must release the old held skill and re-evaluate physical attack geometry")
ctx.game.inventory.equipped = {{slot = -11, item_id = 1322005}}
ctx.game.character.attack_profile = {weapon_id = 1322005, action_set = 1, family = "mace", move_action = 4}
ctx.game.scene.monsters[1].object_id = 1001
ctx.game.player.attack = function() attack_inputs[#attack_inputs + 1] = "ordinary"; return true end
ctx.tick.time = 15.3
assert(hunt_tick(ctx) == nil and attack_inputs[#attack_inputs] == "ordinary",
    "low MP can use a verified ordinary action set rather than the configured spell")
ctx.game.character.attack_profile.move_action = 2
ctx.tick.time = 15.4
assert(hunt_tick(ctx) == nil and attack_inputs[#attack_inputs] == "off",
    "the held ordinary attack must release when the verified standing pose is lost")
ctx.scene.terrain.status = "unavailable"
ctx.tick.time = 16
hunt_tick(ctx)
assert(not ctx.state.combat and attack_inputs[#attack_inputs] == "off",
    "combat stops a ground attack when the terrain observation becomes unavailable")
io_module.poll, io_module.publish, io_module.event, game = saved_poll, saved_publish, saved_event, saved_game
local hunt = require("legacy.lib.hunt")
local terrain, move = require("lib.terrain"), require("lib.move")
local old_plan, old_set, old_step, old_stop = terrain.plan, move.set_path, move.step, move.stop
local plans, patrol_events = 0, {}
local hunt_io
for index = 1, math.huge do
    local name, value = debug.getupvalue(hunt.step, index)
    if not name then break end
    if name == "io_module" then hunt_io = value; break end
end
local old_hunt_event = hunt_io.event
hunt_io.event = function(_, name, data) patrol_events[#patrol_events + 1] = {name, data} end
terrain.plan = function(_, from, to)
    plans = plans + 1
    if to == 3 then return nil, "no_path" end
    return {{kind = "jumpup", from = from, to = to, x = 0, destination = 0, rise = 40}}
end
move.set_path = function(m, path) m.status, m.edges, m.index = "running", path, 1; return true end
move.step = function() return "running" end
move.stop = function(m) m.status = "done" end
local graph = {platforms = {{}, {}, {}}, candidates = {jumpup = {1, 2, 0, 0, 40}}}
local w = {map_id = 1, scene_generation = 1, character = {platform = 1, on_ground = true}}
local c = {state = {}, tick = {time = 0}}
local m = {status = "done"}
assert(hunt.step(c, w, graph, m) == "running" and plans == 1)
assert(hunt.step(c, w, graph, m) == "running" and plans == 1, "active route is cached")
w.character.platform = 3
assert(select(2, hunt.step(c, w, graph, m)) == "plan_throttled" and plans == 1)
c.tick.time = 1
assert(hunt.step(c, w, graph, m) == "running" and plans == 2, "displacement replans target")
w.character.platform = 2
local result, why = hunt.step(c, w, graph, m)
assert(result == "waiting" and why == "arrived")
c.tick.time = 2
result, why = hunt.step(c, w, graph, m)
assert(why == "no_path" and plans == 3, "unreachable platform is skipped")
assert(select(2, hunt.step(c, w, graph, m)) == "refresh")
c.tick.time = 8
assert(select(2, hunt.step(c, w, graph, m)) == "refresh_complete")
hunt.step(c, w, graph, m)
assert(plans == 4, "next cycle revisits reachable platforms")

local failures = {state = {}, tick = {time = 0}, game = {character = {action_idle = true},
    player = {move = function() return true end}}}
local failed_world = {map_id = 2, scene_generation = 1,
    character = {platform = 1, on_ground = true, x = 50}}
local failed_graph = {platforms = {{left = 0, right = 100}, {}, {}},
    candidates = {jumpup = {1, 2, 0, 0, 40}}}
local fm = {status = "done"}
terrain.plan = function(_, from, to, options)
    if options.blocked[from .. ":" .. to] then return nil, "no_path" end
    return {{kind = "jumpup", from = from, to = to, x = 7, destination = 7, rise = 40}}
end
assert(hunt.step(failures, failed_world, failed_graph, fm) == "running")
move.step = function(mover) mover.status, mover.reason = "failed", "no_progress"; return "failed", "no_progress" end
failures.tick.time = 1
hunt.step(failures, failed_world, failed_graph, fm)
assert(not failures.state.blocked and failures.state.hunt_patrol.attempts[2] == 1,
    "transient failure must not block an edge")
local found_edge = false
for _, e in ipairs(patrol_events) do
    if e[1] == "hunt/retry" and e[2].edge_kind == "jumpup" and e[2].edge_x == 7
        and e[2].attempts == 1 and e[2].next_attempt == 2 then found_edge = true end
end
assert(found_edge, "retry event must describe the failed edge and attempt")
failures.tick.time = 10
assert(select(2, hunt.step(failures, failed_world, failed_graph, fm)) == "fallback")
failures.tick.time = 31
assert(hunt.step(failures, failed_world, failed_graph, fm) == "running")
failures.tick.time = 32
hunt.step(failures, failed_world, failed_graph, fm)
assert(failures.state.hunt_patrol.attempts[2] == 2 and not failures.state.hunt_patrol.skipped[2])
failures.tick.time = 62
assert(hunt.step(failures, failed_world, failed_graph, fm) == "running")
failures.tick.time = 63
hunt.step(failures, failed_world, failed_graph, fm)
assert(failures.state.hunt_patrol.skipped[2] and failures.state.hunt_patrol.attempts[2] == 3)
assert(not failures.state.blocked, "transient retries must never block the edge")
local last = patrol_events[#patrol_events]
assert(last[1] == "hunt/skip" and last[2].attempts == 3)
local structural = {state = {}, tick = {time = 0}, game = failures.game}
local sm = {status = "done"}
assert(hunt.step(structural, failed_world, failed_graph, sm) == "running")
move.step = function(mover) mover.status, mover.reason = "failed", "unsupported_edge"; return "failed", "unsupported_edge" end
structural.tick.time = 1
hunt.step(structural, failed_world, failed_graph, sm)
assert(structural.state.blocked["1:2"] and structural.state.hunt_patrol.skipped[2],
    "structural edge failure blocks and skips")

local empty = {state = {}, tick = {time = 0}, game = failures.game}
local em = {status = "done"}
terrain.plan = function() return nil, "no_path" end
hunt.step(empty, failed_world, failed_graph, em)
empty.tick.time = 1
hunt.step(empty, failed_world, failed_graph, em)
empty.tick.time = 2
assert(select(2, hunt.step(empty, failed_world, failed_graph, em)) == "fallback")
local cycle_events = #patrol_events
for t = 3, 120 do empty.tick.time = t; hunt.step(empty, failed_world, failed_graph, em) end
assert(#patrol_events == cycle_events, "exhausted targets must not emit extra cycles")
assert(empty.state.hunt_patrol.skipped[2] and empty.state.blocked["1:2"], "no_path is scoped skip and block")
failed_world.scene_generation = 2
hunt.step(empty, failed_world, failed_graph, em)
assert(empty.state.hunt_patrol.scope == "2:2" and not empty.state.hunt_patrol.skipped[3],
    "scene change rebuilds patrol state")
local ranged_graph = {platforms = {{left = 0, right = 200}, {left = 0, right = 100},
    {left = 0, right = 150}}, candidates = {jumpup = {1, 2, 0, 0, 40, 1, 3, 0, 0, 40}}}
local ranged_world = {map_id = 50, scene_generation = 1, config = {attack_mode = "ranged", min_range = 60},
    character = {platform = 1, on_ground = true, x = 50}}
local ranged_ctx = {state = {}, tick = {time = 0}, game = failures.game}
local ranged_mover = {status = "done"}
terrain.plan = function(_, from, to) return {{kind = "jumpup", from = from, to = to, x = 0, destination = 0, rise = 40}} end
assert(hunt.step(ranged_ctx, ranged_world, ranged_graph, ranged_mover) == "running")
assert(ranged_ctx.state.hunt_patrol.target == 3 and ranged_ctx.state.hunt_patrol.skipped[2])
local skips = 0
for _, e in ipairs(patrol_events) do
    if e[1] == "hunt/skip" and e[2].reason == "narrow_platform" and e[2].platform == 2 then skips = skips + 1 end
end
assert(skips == 1, "narrow platform must emit a single scoped skip")
ranged_world.character.platform = 3
assert(select(2, hunt.step(ranged_ctx, ranged_world, ranged_graph, ranged_mover)) == "arrived")

local visit_events = {}
hunt_io.event = function(_, name, data) visit_events[#visit_events + 1] = {kind = name, data = data} end
local function visit_context(session_id, map_id, scene_generation)
    return {state = {}, tick = {time = 0, script_id = session_id}},
        {ready = true, map_id = map_id, scene_generation = scene_generation}
end
local function observe(ctx, world, time, platform, reason)
    ctx.tick.time = time
    hunt.observe_visit(ctx, world, platform, reason)
end
local function assert_visit(event, expected)
    assert(event and event.kind == "hunt/platform_visit", "visit closure must emit hunt/platform_visit")
    local fields = 0
    for _ in pairs(event.data) do fields = fields + 1 end
    assert(fields == 8, "platform visit data must contain exactly the contracted fields")
    for key, value in pairs(expected) do
        assert(event.data[key] == value, "platform visit " .. key .. " mismatch")
    end
end

-- A landing is confirmed by two consecutive samples, with the first sample as entered_at.
local visit_ctx, visit_world = visit_context("visit-session", 102000000, 7)
observe(visit_ctx, visit_world, 10, 4)
assert(#visit_events == 0 and visit_ctx.state.hunt_visit == nil
    and visit_ctx.state.hunt_visit_candidate.entered_at == 10,
    "the first landing sample must remain an unreported candidate")
observe(visit_ctx, visit_world, 11, 4)
assert(#visit_events == 0 and visit_ctx.state.hunt_visit.platform == 4
    and visit_ctx.state.hunt_visit.entered_at == 10,
    "the second landing sample must confirm the visit from the first sample")

-- A brief unknown sample or one-frame alternate platform must not split A -> A.
observe(visit_ctx, visit_world, 12, nil)
observe(visit_ctx, visit_world, 13, 4)
observe(visit_ctx, visit_world, 14, 5)
observe(visit_ctx, visit_world, 15, 4)
assert(#visit_events == 0 and visit_ctx.state.hunt_visit.platform == 4
    and visit_ctx.state.hunt_visit.departure_at == nil,
    "transient nil or one-frame platform changes must not emit a visit")

-- A -> departure -> two stable B samples closes A once and opens B at B's first sample.
observe(visit_ctx, visit_world, 16, nil)
observe(visit_ctx, visit_world, 17, 5)
observe(visit_ctx, visit_world, 18, 5)
assert(#visit_events == 1, "a confirmed platform transition must close the prior visit exactly once")
assert_visit(visit_events[1], {map_id = 102000000, scene_generation = 7, platform = 4,
    entered_at = 10, left_at = 16, dwell_s = 6, reason = "platform_changed", session_id = "visit-session"})
assert(visit_ctx.state.hunt_visit.platform == 5 and visit_ctx.state.hunt_visit.entered_at == 17,
    "the new visit must start at B's first stable candidate sample")

-- Every explicit lifecycle reason closes the active visit once and preserves the event schema.
for index, reason in ipairs({"death", "retreat", "mode_changed", "travel"}) do
    visit_events = {}
    local reason_ctx, reason_world = visit_context("reason-" .. reason, 200 + index, 3)
    observe(reason_ctx, reason_world, 1, 10 + index)
    observe(reason_ctx, reason_world, 2, 10 + index)
    observe(reason_ctx, reason_world, 5, 10 + index, reason)
    assert(#visit_events == 1, reason .. " must close an active visit exactly once")
    assert_visit(visit_events[1], {map_id = 200 + index, scene_generation = 3, platform = 10 + index,
        entered_at = 1, left_at = 5, dwell_s = 4, reason = reason, session_id = "reason-" .. reason})
    observe(reason_ctx, reason_world, 6, 10 + index, reason)
    assert(#visit_events == 1, reason .. " must not duplicate a closed visit")
end

-- Map identity and generation independently delimit a scene and close with scene_changed.
for _, change in ipairs({
    {field = "map_id", value = 301},
    {field = "scene_generation", value = 9},
}) do
    visit_events = {}
    local scene_ctx, scene_world = visit_context("scene-" .. change.field, 300, 8)
    observe(scene_ctx, scene_world, 20, 6)
    observe(scene_ctx, scene_world, 21, 6)
    scene_world[change.field] = change.value
    observe(scene_ctx, scene_world, 25, 6)
    assert(#visit_events == 1, change.field .. " change must close the prior scene exactly once")
    assert_visit(visit_events[1], {map_id = 300, scene_generation = 8, platform = 6,
        entered_at = 20, left_at = 25, dwell_s = 5, reason = "scene_changed",
        session_id = "scene-" .. change.field})
end

-- An explicit lifecycle decision wins when it coincides with a new scene.
visit_events = {}
local retreat_ctx, retreat_world = visit_context("retreat-transition", 500, 10)
observe(retreat_ctx, retreat_world, 1, 2)
observe(retreat_ctx, retreat_world, 2, 2)
retreat_world.map_id, retreat_world.scene_generation = 501, 11
observe(retreat_ctx, retreat_world, 3, 2, "retreat")
assert(#visit_events == 1 and retreat_ctx.state.hunt_visit_candidate == nil)
assert_visit(visit_events[1], {map_id = 500, scene_generation = 10, platform = 2,
    entered_at = 1, left_at = 3, dwell_s = 2, reason = "retreat", session_id = "retreat-transition"})

-- Any incomplete scene observation closes the visit as observation_lost.
for index, unknown in ipairs({
    {field = "ready", value = false},
    {field = "map_id", value = nil},
    {field = "scene_generation", value = nil},
}) do
    visit_events = {}
    local lost_ctx, lost_world = visit_context("lost-" .. index, 400, 2)
    observe(lost_ctx, lost_world, 30, 7)
    observe(lost_ctx, lost_world, 31, 7)
    lost_world[unknown.field] = unknown.value
    observe(lost_ctx, lost_world, 34, nil)
    assert(#visit_events == 1, unknown.field .. " loss must close the active visit exactly once")
    assert_visit(visit_events[1], {map_id = 400, scene_generation = 2, platform = 7,
        entered_at = 30, left_at = 34, dwell_s = 4, reason = "observation_lost",
        session_id = "lost-" .. index})
end

terrain.plan, move.set_path, move.step, move.stop = old_plan, old_set, old_step, old_stop
hunt_io.event = old_hunt_event
io_module.event = saved_event
print("hunt tests passed")
