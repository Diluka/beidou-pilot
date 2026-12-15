-- Real projection, reducer, shared encoding and a complete low-rate Hunt replay.
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local terrain = require("lib.terrain")
local cells = require("lib.hunt.cells")
local heat = require("lib.hunt.heat")
local observations = require("lib.hunt.observations")
local sampling = require("lib.hunt.sampling")
local mailbox = require("lib.io")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms, nav.ropes, nav.walls = {}, {}, {}
for i, y in ipairs({100, 300}) do
    nav.platforms[i] = {index = i, left = -900, right = 899, open_left = true, open_right = true,
        segments = {-900, 899, y, y}}
end
for kind in pairs(nav.candidates) do nav.candidates[kind] = {} end
nav.terrain_left, nav.terrain_right = -900, 899
local graph = assert(terrain.build(nav))
local grid = cells.grid(graph)
local a, b = cells.at(grid, 1, 5), cells.at(grid, 2, 5)
assert(a.id ~= b.id and a.x_from == b.x_from and cells.at(grid, 1, a.x_to).x_from == a.x_to)
assert(cells.at(grid, 1, 899).x_to == 900 and not cells.at(grid, 1, 900))
local actor = {id = 7, level = 15, job = 100, x = 5, y = 100, on_ground = true, on_rope = false, hp = 100,
    max_hp = 200, experience = 10, party = {status = "joined", id = 42, generation = 2, member_ids = {7, 8}}}
local ally, stranger = {character_id = 8, x = 5, y = 100}, {character_id = 9, x = 5, y = 100}
local scene = {players_complete = true, players = {ally, stranger}}
local attacks = {status = "ok", map_id = 42, scene_generation = 3, events = {}, first_seq = 1, last_seq = 0}
local mob = {active = true, can_fly = false, template_id = 100, object_id = 1, x = 5, y = 100}
local world = {character = actor, map_id = 42, scene_generation = 3, ready = true, monsters_complete = true,
    mobs = {mob, mob}, inventory_info = {status = "ok", checksums_valid = true, capacities = {["2"] = 64},
        items = {{inventory_type = 2, item_id = 2000001, quantity = 10}}}}
local manager = {active_request = {kind = "hunt", request_id = "test", character_id = 7, map_id = 42,
    scene_generation = 3, hp_floor = 0.3}, sessions = {}, targets_map = 42, targets_generation = 3, observed_graph = graph}
local facts, controller = {}, ("a"):rep(32)
local ctx = {tick = {script_id = controller, time = 0}, game = {character = actor, scene = scene, remote_attacks = attacks},
    scene = {terrain = {monster_spawns = {}}}, state = {bot_root = arg[1] or "tmp/bot-test-build"},
    shared = {read = function(topic) return facts[topic] end, publish = function(topic, value, ttl, scope)
        assert(scope == "scene" and ttl <= 7000 and #mailbox.encode(value) <= 1024)
        for _, v in pairs(value) do assert(type(v) ~= "table") end
        facts[topic] = {session_id = controller, scope = scope, value = value}
        return true
    end}}
-- A tie is not authority to use the lower platform index, even for a remote
-- player or a mob. Its unresolved location must not imply zero density.
local tied = {platforms = {nav.platforms[1], nav.platforms[1]}, model = nav.model, navigation = nav}
local ambiguous, frame = observations.capture(ctx, manager, world, tied, false, false)
assert(not ambiguous.platform and not frame.actor and not frame.counts and not next(frame.remote.positions))
assert(ambiguous.mobs[1][1] == 0)
local function event(id, age)
    attacks.last_seq = attacks.last_seq + 1
    attacks.events[#attacks.events + 1] = {seq = attacks.last_seq, parsed = true, character_id = id, age_ms = age}
end
local state
local function tick(ms, gap, reward, seq)
    local point, frame = observations.capture(ctx, manager, world, graph, false, false)
    point.elapsed_ms, point.gap, point.map_id, point.scene_generation = ms, gap, 42, 3
    point.reward_exp, point.reward_seq = reward, seq
    state = heat.observe(state, point, frame)
end
local function row(cell, relation)
    for _, item in ipairs(heat.snapshot(state).cells) do
        if item.id == cell.id and (not relation or relation == item.player_context.party_relation) then return item end
    end
    error("missing " .. cell.id)
end

tick(0, nil, 0, 0)
event(8, 200); event(8, 100); event(9, 50)
actor.hp, actor.experience, world.inventory_info.items[1].quantity = 90, 14, 9
tick(1000, nil, 4, 1)
actor.experience = 22
tick(2000, nil, 4, 1)
local first = row(a)
assert(first.mob_presence.mean_count == 1 and first.actor_exposure.hp_down_observed.total == 10)
assert(first.actor_exposure.potions_down_observed.total == 1 and not first.actor_exposure.hp_potions_used)
assert(first.exp_yield.exp_received == 12 and first.exp_yield.observed_ms == 2000)
-- Even matching contributor deltas can arrive out of phase with the character counter.
assert(not first.exp_yield.by_source.own_combat and first.exp_yield.by_source.unknown == 12)
assert(first.player_context.party_relation == "mixed" and first.player_context.exp_sharing == "unknown")
local activity = first.combat_activity
assert(activity.covered_bins == 2 and activity.active_bins == 1 and not activity.active_bins_by_relation.self)
assert(activity.active_bins_by_relation.teammate == 1 and activity.active_bins_by_relation.non_teammate == 1)
assert(not row(b).actor_exposure and not row(b).exp_yield and row(b).mob_presence.mean_count == 0)
-- No attribution across late broadcasts, player movement, missing cursor or missing observation.
event(9, 1001); tick(3000)
stranger.y = 300; event(9, 500); tick(4000)
attacks.last_seq = 7; attacks.first_seq = 8; attacks.events = {}; tick(5000)
assert(row(a).combat_activity.covered_bins == 2 and not row(b).combat_activity)
world.monsters_complete, actor.hp, actor.experience = false, nil, nil
tick(6000)
world.monsters_complete, actor.hp, actor.experience = true, 10, 500
tick(7000); tick(8000, true); tick(12000)
first = row(a)
assert(first.mob_presence.observed_ms == 5000 and first.actor_exposure.dwell_ms == 7000)
assert(first.actor_exposure.hp_down_observed.observed_ms == 5000 and first.actor_exposure.hp_down_observed.total == 10)
assert(first.exp_yield.observed_ms == 5000 and first.exp_yield.exp_received == 12)
scene.players = {stranger}; tick(13000); tick(14000)
assert(row(a).player_context.party_relation == "non_teammate" and row(a).exp_yield.observed_ms == 1000)
assert(row(b).combat_activity.active_bins_by_relation.non_teammate == 0)
assert(row(a, "mixed").exp_yield.observed_ms == 5000)
scene.players_complete = false; tick(15000); tick(16000)
assert(row(a).player_context.other_players == "incomplete" and not row(a).combat_activity)
actor.level, actor.experience = 16, 1000; tick(17000)
assert(not row(a).exp_yield)
scene.players_complete, scene.players, actor.hp = true, {}, 100

-- Unevenly sampled identical exposure and cross-bin migration; a missing bin is not zero.
state = nil
tick(0); tick(250); tick(500); tick(1000)
world.mobs = {}; tick(1500); tick(3000)
assert(row(a).mob_presence.mean_count == 0.5)
state, world.mobs = nil, {mob}
for t = 0, 29500, 500 do tick(t) end
mob.y = 300
tick(30500)
for t = 31500, 59500, 1000 do tick(t) end
tick(91000)
local left, right = row(a), row(b)
assert(#left.bins == 4 and left.bins[1].mean_count == 1 and left.bins[2].mean_count < 0.02)
assert(right.bins[1].mean_count == 0 and right.bins[2].mean_count > 0.98)
assert(right.bins[3].observed_ms == 0 and not right.bins[3].mean_count and not right.bins[4].mean_count)
for t = 92000, 301000, 1000 do tick(t) end
local map = heat.snapshot(state)
assert(#row(a).bins == 10 and map.from_ms == 30000 and map.to_ms == 301000)
assert(row(b).mob_presence.observed_ms == 239500)
actor.party.generation = 4; tick(302000)
assert(not row(a).exp_yield and row(a).mob_presence.observed_ms == 0)

-- The eight-cell fact must retain an observed high-loss station ahead of
-- one-second transit cells. Once stale it no longer crowds out recent visits.
state = nil
for t = 0, 10 do
    actor.hp, actor.experience = 100 - t * 6, 100 + t
    tick(t * 1000)
end
for i = 1, 9 do
    actor.x = grid[i <= 5 and 1 or 2][i].x_from
    actor.y = i <= 5 and 100 or 300
    tick((9 + i * 2) * 1000); tick((10 + i * 2) * 1000)
end
local _, compact = heat.snapshot(state)
assert(heat.share(ctx, {run_id = "test", character_id = 7, generation = 3}, compact))
local shared = heat.read({controller = controller, read = ctx.shared.read}).heat.cells
assert(#shared <= 8 and shared[1].x_from == a.x_from and shared[1].platform == 1)
assert(shared[1].hp_ms == 10000 and shared[1].hp_down == 60 and shared[1].exp_received == 10)
tick(71000)
_, compact = heat.snapshot(state)
assert(compact.cells[1][1] == 2 and compact.cells[1][2] == actor.x)
actor.x, actor.y, actor.hp, facts["agent.hunt.heat"] = 5, 100, 100, nil

-- Optional argument preserves real JSON files for the cross-language validators.
local open, rename, output = io.open, os.rename, {}
if not arg[1] then
    io.open = function(path, mode)
        if mode == "r" then return nil, "not found", 2 end
        return {seek = function() return 0 end, close = function() return true end,
            write = function(_, body) output[path] = body; return true end}
    end
    os.rename = function(path, dest) output[dest] = output[path]; return true end
end
for t = 0, 10 do
    ctx.tick.time, actor.experience = t, 100 + t
    sampling.step(ctx, manager, world)
    for i = 1, 9 do
        ctx.tick.time = t + i / 10
        sampling.step(ctx, manager, world)
    end
    assert(manager.sampling and not manager.sampling.gap)
    if t == 4 then assert(not facts["agent.hunt.heat"]) end
end
assert(facts["agent.hunt.scene"].value.run_id == controller .. ":1")
local env = {controller = controller, read = ctx.shared.read}
local result = assert(heat.read(env))
assert(result.observed_at == 10 and result.heat.cells[1].exp_ms == 10000 and result.heat.cells[1].exp_received == 10)
assert(result.heat.cells[1].platform == 1 and result.heat.cells[1].mob_ms_count == 0)
env.controller = "old"; assert(not heat.read(env))
if not arg[1] then
    -- A 1.01 s clock crosses into a new bucket at 30.2 s. The network still
    -- has enough recent coverage, while the local consumer sees both bins.
    env.controller = controller
    for t = 1, 20 do
        ctx.tick.time = 10 + t * 1.01
        sampling.step(ctx, manager, world)
    end
    local station = heat.read(env).heat.cells[1]
    assert(station.recent_mob_ms == 200 and station.previous_mob_ms == 30000 and station.recent_mob_ms_count == 0)
    local wire = output[ctx.state.bot_root .. "/hunt.jsonl"]
    assert(wire:find(",30200,30200,0]", 1, true) and wire:find(",30200,30200,30200]", 1, true))
    -- A missing bucket must not inherit last bucket's density or freshness.
    world.monsters_complete = false
    for t = 21, 50 do
        ctx.tick.time = 10 + t * 1.01
        sampling.step(ctx, manager, world)
    end
    assert(output[ctx.state.bot_root .. "/hunt.jsonl"]:find(",30200,0,0]", 1, true))
    world.monsters_complete = true
    local config = require("lib.config")
    local enabled = config.enabled
    config.enabled = function() return false end
    sampling.step(ctx, manager, world)
    assert(not manager.sampling and facts["agent.hunt.scene"].value.inactive and facts["agent.hunt.heat"].value.inactive)
    config.enabled = enabled
    local sample = output[ctx.state.bot_root .. "/hunt.jsonl"]
    assert(sample:find('"hp_margin":40', 1, true) and sample:find('"heat":', 1, true))
    assert(output[ctx.state.bot_root .. "/hunt-heat.json"]:find('"schema":"beidou-hunt-maps/v1"', 1, true))
    sampling.step(ctx, manager, world)
    env.controller = controller
    assert(facts["agent.hunt.scene"].value.run_id == controller .. ":2" and not heat.read(env))
    local resumed = ctx.tick.time
    ctx.tick.time, actor.experience = resumed + 0.5, actor.experience + 12
    sampling.step(ctx, manager, world, true)
    assert(facts["agent.hunt.scene"].value.inactive)
    ctx.tick.time = resumed + 1
    sampling.step(ctx, manager, world)
    local _, after = heat.snapshot(manager.sampling.heat)
    assert(#after.cells == 0, "a paused interval cannot be assigned to the original cell")
    local observed = output[ctx.state.bot_root .. "/hunt.jsonl"]
    assert(not observed:find('"gap":true', 1, true) and observed:find('"seq":2', 1, true),
        "a brief local pause is not a missing role observation")
    ctx.tick.time, actor.experience = resumed + 2, actor.experience + 1
    sampling.step(ctx, manager, world)
    _, after = heat.snapshot(manager.sampling.heat)
    assert(after.cells[1][4] == 1000 and after.cells[1][5] == 1)
    manager.coord = {live = {request_id = "test", epoch = "e", generation = 1},
        applied = {epoch = "e", generation = 1, result = "positioning"}}
    ctx.tick.time, actor.experience = resumed + 2.5, actor.experience + 12
    sampling.step(ctx, manager, world)
    manager.coord, ctx.tick.time = nil, resumed + 3
    sampling.step(ctx, manager, world)
    _, after = heat.snapshot(manager.sampling.heat)
    assert(after.cells[1][4] == 1000 and after.cells[1][5] == 1)
    io.open, os.rename = open, rename
end
print("Hunt heat projection, rolling coverage, remote activity and publication: ok")
