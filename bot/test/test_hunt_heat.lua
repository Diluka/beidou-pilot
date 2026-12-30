package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local terrain = require("lib.terrain")
local cells = require("lib.hunt.cells")
local heat = require("lib.hunt.heat")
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
-- 直接给热力聚合器传入已分格的样本，客户端到样本的投影由正式狩猎场景验证。
local actor = {level = 15, hp = 100, experience = 10, potions = 10, party_generation = 2, cell = a.id}
local positions = {[8] = {cell = a.id, relation = "teammate"}, [9] = {cell = a.id, relation = "non_teammate"}}
local context = {other_players = "seen", party_relation = "mixed", exp_sharing = "unknown"}
local counts = {[a.id] = 1}
local attacks = {status = "ok", map_id = 42, scene_generation = 3, events = {}, first_seq = 1, last_seq = 0}
local function event(id, age)
    attacks.last_seq = attacks.last_seq + 1
    attacks.events[#attacks.events + 1] = {seq = attacks.last_seq, parsed = true, character_id = id, age_ms = age}
end
local state
local function tick(ms, gap, reward, seq)
    local point = {elapsed_ms = ms, gap = gap, map_id = 42, scene_generation = 3, level = actor.level,
        party_generation = actor.party_generation, hp = actor.hp, exp = actor.experience, potions = actor.potions,
        reward_exp = reward, reward_seq = seq}
    local frame = {grid = grid, context = context, actor = actor.cell, counts = counts}
    if context.other_players == "seen" then frame.remote = {source = attacks, positions = positions} end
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
actor.hp, actor.experience, actor.potions = 90, 14, 9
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
positions = {[8] = positions[8], [9] = {cell = b.id, relation = "non_teammate"}}
event(9, 500); tick(4000)
attacks.last_seq = 7; attacks.first_seq = 8; attacks.events = {}; tick(5000)
assert(row(a).combat_activity.covered_bins == 2 and not row(b).combat_activity)
counts, actor.hp, actor.experience = nil, nil, nil
tick(6000)
counts, actor.hp, actor.experience = {[a.id] = 1}, 10, 500
tick(7000); tick(8000, true); tick(12000)
first = row(a)
assert(first.mob_presence.observed_ms == 5000 and first.actor_exposure.dwell_ms == 7000)
assert(first.actor_exposure.hp_down_observed.observed_ms == 5000 and first.actor_exposure.hp_down_observed.total == 10)
assert(first.exp_yield.observed_ms == 5000 and first.exp_yield.exp_received == 12)
positions = {[9] = positions[9]}
context = {other_players = "seen", party_relation = "non_teammate", exp_sharing = "unknown"}
tick(13000); tick(14000)
assert(row(a).player_context.party_relation == "non_teammate" and row(a).exp_yield.observed_ms == 1000)
assert(row(b).combat_activity.active_bins_by_relation.non_teammate == 0)
assert(row(a, "mixed").exp_yield.observed_ms == 5000)
context = {other_players = "incomplete", party_relation = "unknown", exp_sharing = "unknown"}
tick(15000); tick(16000)
assert(row(a).player_context.other_players == "incomplete" and not row(a).combat_activity)
actor.level, actor.experience = 16, 1000; tick(17000)
assert(not row(a).exp_yield)
context = {other_players = "none", party_relation = "none", exp_sharing = "unknown"}
actor.hp = 100

-- Unevenly sampled identical exposure and cross-bin migration; a missing bin is not zero.
state = nil
tick(0); tick(250); tick(500); tick(1000)
counts = {}; tick(1500); tick(3000)
assert(row(a).mob_presence.mean_count == 0.5)
state, counts = nil, {[a.id] = 1}
for t = 0, 29500, 500 do tick(t) end
counts = {[b.id] = 1}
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
actor.party_generation = 4; tick(302000)
assert(not row(a).exp_yield and row(a).mob_presence.observed_ms == 0)

-- 短暂经过的格子不能挤掉高损失站位；过期后按新鲜度重排。
state = nil
for t = 0, 10 do
    actor.hp, actor.experience = 100 - t * 6, 100 + t
    tick(t * 1000)
end
for i = 1, 9 do
    actor.cell = grid[i <= 5 and 1 or 2][i].id
    tick((9 + i * 2) * 1000); tick((10 + i * 2) * 1000)
end
local _, compact = heat.snapshot(state)
local station = compact.cells[1]
assert(station[1] == 1 and station[2] == a.x_from)
assert(station[6] == 10000 and station[7] == 60 and station[5] == 10)
tick(71000)
_, compact = heat.snapshot(state)
assert(compact.cells[1][1] == 2 and compact.cells[1][2] == grid[2][9].x_from)
