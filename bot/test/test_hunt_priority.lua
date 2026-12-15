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

-- 真实 combat 会话与趋势采样；仅替换原生场景、消息、按键、射线和文件写入边界。
local protocol = require("lib.agent.protocol")
local geometry = require("lib.hunt.geometry")
local cells = require("lib.hunt.cells")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms = {{index = 1, left = 0, right = 300, segments = {0, 300, 100, 100}}}
local actor = {
    id = 7, x = 0, y = 100, hp = 100, max_hp = 100, mp = 30, level = 10, experience = 100,
    job = 200, on_ground = true, action_idle = true, magic_origin_is_caster = true, skills_complete = true,
    skills = {[2001004] = {level = 1, resource = {mpCon = 6, mad = 20}}},
}
local task = {
    executor = "combat", task_id = "c", goal_id = "g", request_id = "r", map_id = 1, scene_generation = 8,
    hunt = true, hp_floor = 0.3, directive_topic = "agent.combat.directive", mob_ids = "100101",
    controller = "ctrl", worker = "combat", request_kind = "hunt",
}
local order = {
    version = 1, goal_id = "g", request_id = "r", combat_id = "c", map_id = 1, scene_generation = 8,
    phase = "fight", platform = 1, mode = "area_continuous", region_left = 0, region_right = 300,
    region_top = 0, region_bottom = 200,
}
local scene = {
    run_id = "ctrl:1", character_id = 7, map_id = 1, generation = 8, request_id = "r",
    terrain_version = assert(geometry.version(nav)), start = 0, observed_at = 0,
}
local facts = {
    [protocol.task_topic("combat")] = {value = task, session_id = "sched"},
    [task.directive_topic] = {value = order, session_id = "sched"},
    ["agent.goal.request"] = {value = {kind = "hunt", request_id = "r"}, session_id = "ctrl"},
    ["agent.hunt.scene"] = {value = scene, session_id = "ctrl", scope = "scene"},
}
local held, releases, blocked, latest, writes = nil, 0, nil, nil, 0
local ctx = {
    tick = {script_id = "combat", time = 0}, state = {controller = "ctrl", scheduler = "sched"},
    scene = {terrain = {navigation = nav}},
    game = {
        character = actor, world = {ready = true, map_id = 1, scene_generation = 8, facing = "right"},
        scene = {monsters_complete = true, players_complete = true, players = {}},
        player = {skill = function(id)
            if not id then releases = releases + 1 end
            held = id
            return true
        end},
        attack_terrain = function(_, id) return id ~= blocked end,
    },
    shared = {
        read = function(topic) return facts[topic] end,
        publish = function(topic, value) facts[topic] = {value = value}; return true end,
    },
    events = {publish = function() return true end},
}
require("lib.io").event = function() return true end
cells.publish = function(_, payload)
    latest, writes = payload.ranking, writes + 1
    return true
end
dofile("bot/agent_combat.lua")

local function mob(id, x, template)
    return {object_id = id, template_id = template or 100101, x = x, y = 100, active = true, hp_percent = 100,
        attack_rect = {left = x - 16, right = x + 16, top = 70, bottom = 100}}
end
local function step(ms, far)
    ctx.tick.time, scene.observed_at = ms / 1000, ms / 1000
    ctx.game.scene.monsters = {mob(1, 70), mob(3, 40, 100100), far and mob(2, far)}
    assert(main(ctx) == true, ctx.state.combat_error)
    return facts[protocol.state_topic("combat")].value
end

assert(step(0, 200).target_id == 1 and held == 2001004)
local initial = releases
actor.hp = 85
for ms = 50, 700, 50 do step(ms, 200 - ms / 7) end
assert(latest and latest.targets[1].reason == "closing_under_pressure" and #latest.targets == 2)
assert(facts[protocol.state_topic("combat")].value.target_id == 2 and writes < 8)
blocked = 2
assert(step(710, 99).target_id == 1 and releases == initial)
blocked = nil
assert(step(720, 98).target_id == 2 and releases == initial)
assert(step(730).target_id == 1 and step(740, 96).target_id == 1)
for ms = 750, 5500, 50 do
    if ms == 1250 then actor.hp = 68 end
    step(ms, ms < 4600 and 210 or 210 - (ms - 4600) / 7)
end
assert(latest.pressure == "limited" and latest.recent.pressure == "high" and latest.targets[1].basis == "recent")
assert(facts[protocol.state_topic("combat")].value.target_id == 2)
-- 同一个对象转为停留后不再有迫近优先权；随后观察到实收经验、对象远离，改按机会考虑。
for ms = 5550, 6500, 50 do step(ms, 85) end
assert(facts[protocol.state_topic("combat")].value.target_id == 1)
actor.experience = 125
for ms = 6550, 7500, 50 do step(ms, 85 + (ms - 6500) / 10) end
assert(latest.targets[1].object_id == 2 and latest.targets[1].reason == "opportunity_with_exp")
assert(latest.exp_received == 25 and facts[protocol.state_topic("combat")].value.target_id == 2)
order.skip_ids = "1,2"
for ms = 7550, 8200, 50 do step(ms, 95) end
assert(require("lib.io").encode(latest.targets) == "[]" and not held)
actor.hp = 25
step(8250, 94)
assert(not held and ctx.state.result.status == "unsafe")
print("hunt priority ok")
