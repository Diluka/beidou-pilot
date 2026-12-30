package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local priority = require("lib.hunt.priority")

-- 同场对照：近处静止，较远者快速迫近，另一只的机会窗口正在缩短。
local function track(id, distance, direction, speed)
    return {
        object_id = id, direction = direction, closing_speed = speed,
        points = {{at_ms = 500, distance = distance, samples = 4}},
    }
end

local function bin(at, loss, recovery, exp)
    return {
        at_ms = at, samples = 4, nearby_count = 3, hp_observed_ms = 200, exp_observed_ms = 200,
        hp_down_observed = loss, hp_up_observed = recovery, exp_received = exp,
    }
end

local graph = {
    bin_ms = 250, last_sample_ms = 700, max_hp = 100,
    targets = {track(1, 20, "stationary", 0), track(2, 160, "approaching", 220), track(3, 100, "receding", -30)},
    encounter = {bin(0, 1, 0, 0), bin(250, 0, 1, 20), bin(500, 0, 0, 0)},
}
local rank = priority.rank(graph, 700)
assert(rank.targets[1].object_id == 3 and rank.targets[1].reason == "opportunity_with_exp")
assert(rank.pressure == "limited" and rank.attribution == "encounter" and rank.exp_received == 20)
graph.encounter[3] = bin(500, 15, 0, 0)
rank = priority.rank(graph, 700)
assert(rank.targets[1].object_id == 2 and rank.targets[1].reason == "closing_under_pressure")
assert(rank.pressure == "high" and rank.hp_down_observed == 16 and rank.potions == "unknown")
graph.targets[2].closing_speed = 5
assert(priority.rank(graph, 700).targets[1].object_id == 3)
graph.targets[2] = track(2, 160, "stationary", 0)
assert(priority.rank(graph, 700).targets[1].object_id == 3)
graph.targets[2] = track(2, 160, "approaching", 220)
graph.encounter = {bin(0, 5, 5, 0), bin(250, 5, 5, 0), bin(500, 0, 0, 0)}
assert(priority.rank(graph, 700).targets[1].reason == "closing_under_pressure")
graph.encounter[1], graph.encounter[2] = bin(0, 0, 0, 0), bin(250, 0, 0, 0)
graph.encounter[1].nearby_count = 1
assert(priority.rank(graph, 700).targets[1].reason == "closing_in_crowd")
graph.targets[2].points[2] = {at_ms = 500, samples = 0}
rank = priority.rank(graph, 700)
assert(rank.targets[2].motion == "unknown" and rank.targets[2].tier == 0)
graph.encounter = {}
graph.targets[2] = track(2, 160, "receding", -120)
rank = priority.rank(graph, 700)
assert(rank.pressure == "unknown" and rank.yield == "unknown" and rank.targets[1].reason == "opportunity")
rank = priority.rank(graph, 1000)
for _, row in ipairs(rank.targets) do assert(row.tier == 0 and row.reason == "unknown") end

-- 只换旧窗口的结算，最后两秒完全相同。重复读取同一关桶不放大分母或收益。
local recent = require("lib.combat.recent")
local function history(loss)
    local state = {trend_window = {scene = {run_id = "r", generation = 1}}}
    local g = {
        bin_ms = 250, max_hp = 100, player_context = {other_players = "none"},
        targets = {track(1, 100, "approaching", 190), track(2, 80, "receding", -10)}, encounter = {},
    }
    local summary
    for at = 0, 5000, 250 do
        local row = bin(at, at < 3000 and loss or 0, 0, at == 500 and 42 or 0)
        row.first_ms, row.last_ms, row.actor_cell_id = at, at + 200, "a"
        local bins = g.encounter
        bins[#bins + 1] = row
        if #bins > 8 then table.remove(bins, 1) end
        g.from_ms, g.last_sample_ms = bins[1].first_ms, row.last_ms
        for _, target in ipairs(g.targets) do target.points[1].at_ms = at end
        recent.observe(state, g)
        summary = recent.observe(state, g)
    end
    assert(summary.exp_received == 42 and summary.exp_observed_ms == 2400 and summary.to_ms < g.from_ms)
    return priority.rank(g, g.last_sample_ms, summary), state, g
end
local low, previous, current = history(0)
local high = history(3)
assert(low.pressure == "limited" and high.pressure == "limited")
assert(low.targets[1].object_id == 2 and low.targets[1].basis == "recent" and low.recent.yield == "observed")
assert(high.targets[1].object_id == 1 and high.targets[1].basis == "recent" and high.recent.pressure == "high")
local last = current.encounter[#current.encounter]
last.actor_cell_id = "b"
assert(not recent.observe(previous, current))
last.actor_cell_id = "a"
current.player_context = {other_players = "seen"}
assert(not recent.observe(previous, current))
local _, prior, live = history(3)
prior.trend_window.scene = {run_id = "r", generation = 2}
assert(not recent.observe(prior, live))
_, prior, live = history(3)
live.last_sample_ms = 40000
assert(not recent.observe(prior, live))
