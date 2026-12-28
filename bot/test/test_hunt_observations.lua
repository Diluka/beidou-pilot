-- Synthetic native read-only tables and flat cross-session facts only. No live files or input APIs.
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local observations = require("lib.hunt.observations")
local terrain = require("lib.terrain")
local world = require("lib.world")
local config = require("lib.config")
local observe = dofile("bot/observation/map_heat_observer.lua").main
local settings = {map_heat_enabled = 1, metrics_enabled = 1}
config.read = function(path) if path:match("/config.conf$") then return settings end end

local function readonly(data)
    if type(data) ~= "table" then return data end
    local values = {}
    for k, v in pairs(data) do values[k] = readonly(v) end
    return setmetatable({}, {__index = values, __len = function() return #values end,
        __pairs = function() return pairs(values) end, __newindex = function() error("read only") end})
end

local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms[1].foothold_ids = {51}
local graph = assert(terrain.build(readonly(nav)))
local game_world = {ready = true, map_id = 11, scene_generation = 2}
local c = {id = 7, level = 30, job = 0, hp = 209, mp = 0, experience = 123, mesos = 500, mesos_checksum_valid = true,
    x = 25, y = 100, on_ground = true, on_rope = false, party = {status = "none", generation = 3}}
local inv = {status = "ok", checksums_valid = true, capacities = {["2"] = 64}, unavailable = {},
    equipped = {{slot = -11, item_id = 1452051}}, items = {}}
for i, item in ipairs({2060000, 2070000, 2330000, 2000001, 2010000, 2020000, 2050000, 2040000}) do
    inv.items[i] = {inventory_type = 2, item_id = item, quantity = i, slot = i}
end
local scene = {monsters_complete = true, monsters = {}}
local function mob(id, template, x, y)
    return {object_id = id, template_id = template, x = x, y = y, active = true, can_fly = false}
end
local request = {kind = "hunt", character_id = 7, map_id = 11, scene_generation = 2, request_id = "hunt"}
local order = {request_id = "hunt", goal_id = "s:g1", combat_id = "s:t2", map_id = 11, scene_generation = 2,
    version = 3, phase = "fight"}
local combat = {request_id = "hunt", goal_id = "s:g1", task_id = "s:t2", map_id = 11, scene_generation = 2,
    hunt_version = 3, phase = "engaged", skill_id = 1001004, attacks = 11}
local manager = {active_request = request, sessions = { ["agent:scheduler"] = {session_id = "s"},
    ["agent:combat"] = {session_id = "c"} }}
local facts = { ["agent.goal.request"] = {session_id = "m", value = request},
    ["agent.goal.status"] = {session_id = "s", value = {request_id = "hunt", goal_id = "s:g1", state = "active"}},
    ["agent.combat.directive"] = {session_id = "s", value = order},
    ["agent.state.combat"] = {session_id = "c", value = combat} }
local ctx = {tick = {time = 1, script_id = "m"}, state = {}, shared = {read = function(topic) return facts[topic] end},
    scene = readonly({terrain = {status = "available", monster_spawns = {
        {x = 100, y = 80, foothold = 51}, {x = 50, y = 100}, {x = 120, y = 80}}}})}
local function capture(paused, geometry)
    ctx.game = readonly({world = game_world, character = c, inventory = inv, scene = scene})
    return observations.capture(ctx, manager, world.observe(ctx), graph, paused, geometry)
end

local p = capture(false, true)
assert(p.phase == "fight" and p.combat_task == "c:s:t2" and p.attacks == 11 and p.skill == 1001004)
combat.skill_id, combat.target_id = 0, 55
assert(capture().skill == 0)
combat.phase = "positioning"
assert(capture().skill == nil)
combat.phase, combat.target_id, combat.skill_id = "engaged", nil, 1001004
assert(p.mode == "solo" and p.party_generation == 3 and not p.party_id and not p.scope)
assert(p.hp == 209 and p.mp == 0 and p.exp == 123 and p.mesos == 500 and p.level == 30 and p.job == 0)
assert(p.weapon == 1452051 and p.ammo == 6 and p.potions == 22)
assert(p.x == 25 and p.y == 100 and p.platform == 1 and p.rope == false)
assert(#p.mobs == 0 and #p.platforms == 4 and table.concat(p.platforms[1], ",") == "1,0,100,100,2")
assert(p.platforms[2][5] == 1 and p.platforms[3][5] == 0 and not p.reward_exp and not p.reward_seq)
assert(not capture().platforms)
inv.items[1].quantity, inv.items[5].quantity, c.mesos_checksum_valid = -1, nil, false
p = capture()
assert(not p.ammo and not p.potions and not p.mesos)
inv.items, inv.unavailable = {}, {"missing"}
assert(not capture().ammo)
inv.unavailable, inv.checksums_valid = {}, false
assert(not capture().potions and not capture().weapon)
inv.checksums_valid = true
assert(capture().potions == 0 and capture().ammo == 0)

for phase, expected in pairs({wait = "wait", travel = "travel", scout = "travel", paused = "paused", x = "unknown"}) do
    order.phase = phase
    assert(capture().phase == expected)
end
order.phase = "fight"
assert(capture(true).phase == "paused" and not capture(true).attacks)
for key, value in pairs({request_id = "old", map_id = 3, scene_generation = 1, goal_id = "s:g2"}) do
    local old = order[key]
    order[key] = value
    assert(capture().phase == "unknown" and not capture().attacks)
    order[key] = old
end
for key, value in pairs({request_id = "old", map_id = 3, scene_generation = 1, goal_id = "s:g2", task_id = "s:t1",
    hunt_version = 2, scope_seq = 3, phase = "stopped"}) do
    local old = combat[key]
    combat[key] = value
    p = capture()
    assert(p.phase == "fight" and not p.attacks and not p.skill and not p.combat_task)
    combat[key] = old
end
facts["agent.combat.directive"].session_id = "other"
assert(capture().phase == "unknown")
facts["agent.combat.directive"].session_id = "s"
manager.sessions["agent:combat"].session_id = "restarted"
assert(not capture().attacks)
facts["agent.state.combat"].session_id = "restarted"
assert(capture().combat_task == "restarted:s:t2")

c.party = {status = "joined", generation = 4, id = 25, member_ids = {7, 8}}
local live = {party_id = 25, party_generation = 4, participants = "7,8", character_id = 7, phase = "active",
    epoch = "e", generation = 1, revision = 6, request_id = "hunt", map_id = 11, scene_generation = 2}
manager.coord = {live = live, scope_seq = 2}
assert(capture().mode == "party" and not capture().attacks)
order.scope_seq, combat.scope_seq = 2, 2
manager.coord.applied = {result = "positioning", epoch = "e", generation = 1, revision = 6}
p = capture()
assert(p.mode == "coordinated" and p.scope == "e:1" and p.party_id == 25 and p.party_generation == 4 and p.attacks == 11)
live.revision = 7
assert(capture().scope == p.scope)
live.phase = "hold"
assert(capture().mode == "party")
live.phase, c.party.generation = "active", 5
assert(capture().mode == "party" and not capture().scope)
c.party = nil
assert(capture().mode == "unknown")
manager.coord.live = nil
assert(capture().phase == "unknown" and not capture().attacks)

scene.monsters = {mob(1, 10, 10, 100), mob(1, 10, 10, 100), mob(2, 10, 30, 100), mob(3, 11, 30, 100),
    mob(4, 10, 110, 80), mob(5, 10), mob(6, 10, 15, 100), mob(7, 10, 15, 100), mob(8, 10, 15, 100)}
scene.monsters[7].can_fly, scene.monsters[8].active, scene.monsters[9].hp_percent = true, false, 0
local rows = capture().mobs
assert(#rows == 4 and table.concat(rows[1], ",") == "1,10,2" and table.concat(rows[2], ",") == "1,11,1")
assert(table.concat(rows[3], ",") == "2,10,1" and table.concat(rows[4], ",") == "0,10,2")
c.on_ground, c.on_rope = false, true
assert(not capture().platform and capture().rope)
local original = graph
graph = nil
p = capture(false, true)
assert(not p.platforms and not p.platform and table.concat(p.mobs[1], ",") == "0,10,5")
graph = original
scene.monsters_complete = false
assert(not capture().mobs)
scene.monsters_complete, scene.monsters[1].template_id = true, nil
assert(not capture().mobs)
for i = 1, 257 do scene.monsters[i] = mob(i, i, 20, 100) end
assert(not capture().mobs)
for i = 1, 513 do scene.monsters[i] = mob(i, 10, 20, 100) end
assert(not capture().mobs)
-- A graph with many segments must not trigger object-by-segment scans.
scene.monsters = {mob(1, 10, 20, 100), mob(2, 10, 20, 100)}
local segments = setmetatable({}, {__len = function() return 4 * 40000 end,
    __index = function() error("unexpected segment scan") end})
graph = {platforms = {{left = 0, right = 100, segments = segments}}}
p = capture(false, true)
assert(not p.mobs and not p.platforms)
graph = original
scene.monsters = {}

-- Real observer publication below the heat threshold, including idle expiry and restart.
local rewards = {status = "ok", source = "beidou_1_12_contributor_kill_reward", map_id = 11, scene_generation = 2,
    total_experience = 0, kills = {}}
local sent, full = 0, false
local observer = {tick = {}, state = {}, game = {character = c, world = game_world, combat_rewards = rewards},
    shared = {read = ctx.shared.read, publish = function(topic, value, ttl, scope)
        if full then return false, "shared_capacity" end
        assert(scope == "scene" and ttl < 1000)
        for _, v in pairs(value) do assert(type(v) == "string" or type(v) == "number") end
        facts[topic] = {session_id = "resident-map-heat", scope = scope, value = value}
        sent = sent + 1
        return true
    end}}
local function tick(now, reason)
    ctx.tick.time, observer.tick.time = now, now
    local status, why = observe(observer)
    assert(status == "waiting" and why == (reason or "awaiting_three_kills"))
    return capture()
end
request.kind = "maintenance"
assert(not tick(0).reward_exp and sent == 0)
request.kind = "hunt"
assert(tick(1).reward_seq == 0 and capture().reward_exp == 0)
tick(1.1)
assert(sent == 1)
rewards.total_experience, rewards.kills = 20, {{sequence = 2, age_ms = 0, experience = 10},
    {sequence = 1, age_ms = 20, experience = 10}, {sequence = 2, age_ms = 0, experience = 10}}
assert(tick(2).reward_seq == 2 and capture().reward_exp == 20)
rewards.kills = {}
assert(tick(33).reward_seq == 2)
observer.state = {}
assert(not tick(34).reward_seq and capture().reward_exp == 20)
rewards.kills, rewards.total_experience = {{sequence = 3, age_ms = 0, experience = 10}}, 30
assert(tick(35).reward_seq == 3)
local fact = facts["agent.hunt.rewards"]
for k, v in pairs({character_id = 8, map_id = 0, scene_generation = 1, observed_at = 36, request_id = "old",
    controller = "other"}) do
    local old = fact.value[k]
    fact.value[k] = v
    assert(not capture().reward_exp and not capture().reward_seq)
    fact.value[k] = old
end
fact.session_id = "other"
assert(not capture().reward_exp)
fact.session_id = "resident-map-heat"
full = true
rewards.kills = {{sequence = 4, age_ms = 0, experience = 10}, {sequence = 3, age_ms = 1, experience = 10},
    {sequence = 2, age_ms = 2, experience = 10}}
assert(not tick(36, "standing_context_unavailable").reward_exp)
full, rewards.source = false, "other"
assert(not tick(37, "kill_rewards_unavailable").reward_seq)
settings.metrics_enabled, rewards.source = 0, "beidou_1_12_contributor_kill_reward"
assert(not tick(38, "standing_context_unavailable").reward_exp)
settings.map_heat_enabled = 0
assert(not tick(39, "disabled").reward_exp and not observer.state.heat)
settings.manage_metrics = "1"
assert(tick(40, "disabled").reward_exp == 30 and not observer.state.heat)
settings.manage_map_heat = "1"
assert(tick(41, "standing_context_unavailable").reward_exp == 30 and observer.state.heat)

-- 首关在热力尚未开启时也收到本人贡献；不复用普通狩猎的累计数。
facts["agent.kpq"] = {session_id = "m", value = {actor = 7, worker = "first"}}
request.kind = "kpq"
rewards.kills = {{sequence = 5, age_ms = 250, experience = 10}}
rewards.total_experience = 40
tick(42)
local award = facts["agent.kpq.reward"].value
assert(award.worker == "first" and award.actor == 7 and award.scene == 2 and award.sequence == 5 and award.at == 41.75)
facts["agent.kpq.reward"] = nil
rewards.kills[1].age_ms = 1000
tick(43)
assert(not facts["agent.kpq.reward"])
rewards.kills[1].age_ms, facts["agent.kpq"].value.actor = 100, 8
tick(44)
assert(not facts["agent.kpq.reward"])
print("hunt observation tests passed")
