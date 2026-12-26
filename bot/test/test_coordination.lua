-- 主控集成：真实文件、原命令及安全路径；只替换原生会话、共享事实和时钟。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local manager = require("lib.agent.manager")
local coord = require("lib.agent.coordination")
local advice = require("lib.hunt.advice")
local band = require("lib.hunt.band")
local mailbox = require("lib.io")
local protocol = require("lib.agent.protocol")
local root = "tmp/bot-test-build/coordination"
assert(os.execute("mkdir -p " .. root .. "/queue/done"))
local function write(name, text)
    local f = assert(io.open(root .. "/" .. name, "wb"))
    assert(f:write(text))
    assert(f:close())
end
local function disk()
    local f = assert(io.open(root .. "/state.json"))
    local text = f:read("*a")
    f:close()
    return text
end

local clock, wall = 0, 1800000000
os.time = function() return wall end
local actor = {id = 101, job = 212, level = 150, hp = 100, max_hp = 100, mp = 90, max_mp = 100, x = 1500, y = 35}
local world = {ready = true, map_id = 104000100, scene_generation = 3, character = actor}
local state, ctx, facts, sessions, order, move, combat, fail_publish, packet
local function tick(delta, pause)
    clock = clock + (delta or 0.1)
    ctx.tick.time = clock
    if pause then
        coord.step(ctx, state, world, clock, true)
        mailbox.publish(ctx, world, clock, "agent")
    else
        assert(manager.step(ctx, state))
    end
    return ctx.state.coordination
end
local function assignment()
    return facts[band.TOPIC] and facts[band.TOPIC].value
end
local function issue(phase, revision, bad)
    local active = phase == "active"
    packet.phase, packet.revision = phase, revision
    packet.x_min, packet.x_max, packet.assist_px = active and -669 or 0, active and 990 or 0, active and 20 or 0
    packet.issued_ms, packet.lease_until_ms = wall * 1000, wall * 1000 + 8000
    local lines = {}
    for k, value in pairs(packet) do lines[#lines + 1] = k .. "=" .. value .. "\n" end
    local text = table.concat(lines)
    write("coord.conf", bad and bad(text) or text)
end
local function setup(policy)
    write("config.conf", "target_job=212\nresident_rewards_enabled=0\n" .. (policy or ""))
    write("coord.conf", "")
    write("advice.conf", "")
    state, facts, sessions, fail_publish = manager.new(), {}, {}, false
    actor.hp, world.scene_generation = 100, 3
    actor.party = {status = "joined", id = 37.0, generation = 6.0, member_ids = {102.0, 9.0, 101.0}}
    ctx = {
        state = {bot_root = root}, plugin_root = "bot", plugin_package_root = "bot",
        tick = {script_id = ("c"):rep(32), control_release_pending = false, session_status = function(id) return sessions[id] end},
        plugins = {start = function(id) sessions[id] = {status = "running", control_released = true}; return id end},
        game = {world = world, character = actor, scene = {players_complete = true, players = {{character_id = 102}, {character_id = 102}}}},
        scene = {terrain = {status = "available", navigation = {terrain_left = -668.5, terrain_right = 2648.2}}},
        events = {publish = function() end},
        shared = {
            read = function(k) return facts[k] end,
            publish = function(k, v, ttl, scope)
                if k == band.TOPIC then
                    assert(scope == "scene" and ttl >= 8000 and protocol.flat(v) and #mailbox.encode(v) <= 1024)
                    if fail_publish then return false, "shared_full" end
                end
                facts[k] = {session_id = ctx.tick.script_id, value = v}
                return true
            end,
        },
    }
    state.active_request = {kind = "hunt", request_id = "hunt-a", character_id = 101, map_id = world.map_id,
        scene_generation = world.scene_generation, hp_floor = 0.3}
    state.hunt = {request_id = "hunt-a", phase = "fight"}
    state.targets, state.targets_at, state.targets_map, state.targets_generation = {}, math.huge, world.map_id, 3
    assert(not tick().eligible)
    local scheduler = state.sessions["agent:scheduler"].session_id
    local goal = scheduler .. ":g1"
    local function fact(topic, owner, t)
        t.request_id, t.goal_id, t.map_id, t.scene_generation = "hunt-a", goal, world.map_id, 3
        facts[topic] = {session_id = owner, value = t}
        return t
    end
    fact("agent.goal.status", scheduler, {state = "active"})
    order = fact("agent.combat.directive", scheduler, {phase = "wait", version = 1})
    for _, role in ipairs({"movement", "combat"}) do
        local id = scheduler .. (role == "movement" and ":t1" or ":t2")
        order[role .. "_id"] = id
        fact(protocol.task_topic(role), scheduler, {task_id = id, executor = role, hunt = true})
        fact(protocol.state_topic(role), state.sessions["agent:" .. role].session_id,
            {task_id = id, executor = role, hunt_version = 1, phase = "wait"})
    end
    move, combat = facts["agent.state.movement"].value, facts["agent.state.combat"].value
    packet = {schema = 2, party_id = 37, party_generation = 6, participants = "101,102",
        bot_id = "dev/花花", session_id = ctx.tick.script_id, character_id = 101,
        request_id = "hunt-a", goal_id = goal, map_id = world.map_id, scene_generation = 3,
        epoch = ("b"):rep(32), generation = 4, x_max_inclusive = 0}
end
local function adopt(version, phase, reason)
    local a = assignment()
    order.phase, order.reason, order.version, order.scope_seq = phase, reason, version, a.scope_seq
    order.coord_entry = reason == "coord_entry" or nil
    for _, f in ipairs({move, combat}) do
        f.phase, f.reason, f.hunt_version, f.scope_seq, f.coord_revision = phase, reason, version, a.scope_seq, a.revision
    end
    move.applied_version = version
end
local function hold()
    issue("hold", 1)
    assert(tick().eligible and assignment().phase == "hold")
    adopt(2, "paused", "coord_hold")
end
local function active()
    setup()
    hold()
    assert(tick().applied == nil and tick().applied.result == "hold")
    issue("active", 2)
    tick(0.5)
    adopt(3, "scout", "coord_entry")
    assert(tick().applied.result == "positioning")
end

-- 同一 Hunt 的软建议没有分配权。只使用当前可见的本端位置，旧建议不能跨撤约复活。
setup()
ctx.game.scene.players = { { character_id = 102, x = 1340, y = 35 } }
local sample = tick()
local function hint(seq, peer)
    return ("shared %s 101 hunt-a %s 104000100 3 37 6 %d %d %d %d\n"):format(
        ctx.tick.script_id, packet.goal_id, seq, peer, wall * 1000, wall * 1000 + 2500)
end
local function current()
    return advice.current({runtime = {band = state.coord.live}, id = packet.goal_id, spec = packet}, {
        controller = ctx.tick.script_id, real_now = clock, character = actor, players = function() return ctx.game.scene end,
        read = ctx.shared.read })
end
local raw = hint(sample.sample_seq, 102)
write("advice.conf", raw)
tick(0.51)
local fact = assert(facts[advice.TOPIC])
assert(protocol.flat(fact.value) and #mailbox.encode(fact.value) <= 1024 and not assignment())
fact.scope = "scene"
assert(current().x == 1340 and not state.coord.applied)
actor.party.generation = 7
assert(not current())
actor.party.generation = 6
ctx.game.scene.players_complete = false
assert(not current())
ctx.game.scene.players_complete = true
local deadline = fact.value.deadline
tick(0.51)
assert(current() and facts[advice.TOPIC].value.deadline == deadline)
tick(1.1)
assert(not current() and not assignment())
for _, invalid in ipairs({raw:gsub("hunt%-a", "old"), raw:gsub(" 37 6 ", " 37 5 "),
        hint(ctx.state.coordination.sample_seq, 999), raw .. "phase=active\n"}) do
    write("advice.conf", invalid)
    tick(0.51)
    assert(not current() and not assignment())
end
write("advice.conf", hint(ctx.state.coordination.sample_seq, 102))
issue("hold", 1)
tick(0.51)
assert(assignment().phase == "hold" and not current())
issue("release", 2)
tick(0.51)
assert(assignment().phase == "release" and not current())
assert(state.active_request.request_id == "hunt-a")

active()
write("config.conf", "target_job=212\nresident_rewards_enabled=0\nmanage_coordination=0\n")
assert(tick().reason == "disabled" and assignment().phase == "release" and not state.coord.live)
assert(state.active_request.request_id == "hunt-a")
setup("coordination=off\n")
issue("hold", 1)
local open = io.open
io.open = function(path, mode) assert(not path:match("/coord.conf$")); return open(path, mode) end
assert(tick().reason == "disabled" and not assignment())
io.open = open
setup()
issue("hold", 1)
actor.party = nil
assert(not tick().eligible and not assignment() and ctx.state.coordination.goal_id == packet.goal_id)
assert(disk():find('"party_status":"unknown"', 1, true) and disk():find('"party_generation":null', 1, true))
assert(disk():find('"party_member_ids":null', 1, true) and disk():find('"party_id":null', 1, true))
actor.party = {status = "none", generation = 4}
assert(not tick().eligible and not assignment() and disk():find('"party_status":"none"', 1, true))
for _, ids in ipairs({{}, {102}, {101, 102, 102}, {0, 101, 102}, {101, 102, 103, 104, 105, 106, 107}}) do
    actor.party = {status = "joined", id = 37, generation = 6, member_ids = ids}
    assert(not tick().eligible and not assignment())
end
setup()
local sender = facts["agent.state.movement"].session_id
facts["agent.state.movement"].session_id = "other"
assert(not tick().eligible)
facts["agent.state.movement"].session_id = sender
order.phase = "paused"
assert(not tick().eligible)
order.phase = "wait"
local sample = tick()
assert(sample.eligible and sample.terrain_left == -669 and sample.terrain_right == 2649)
assert(sample.schema == 2 and sample.party_status == "joined" and sample.party_id == 37 and sample.party_generation == 6)
assert(sample.advisory_version == 1 and disk():find('"advisory_version":1', 1, true))
assert(disk():find('"party_member_ids":[102,9,101]', 1, true))
assert(disk():find('"visible_ids":[102,102]', 1, true) and disk():find('"applied":null', 1, true))
ctx.game.scene.players = {}
assert(tick(0.1).sample_seq == sample.sample_seq)
assert(tick(1).sample_seq == sample.sample_seq + 1 and disk():find('"visible_ids":[]', 1, true))
for _, bad in ipairs({
    function(t) return t .. "advisory=1\n" end,
    function(t) return t .. "unknown=1\n" end, function(t) return t .. "schema=2\n" end,
    function(t) return t:gsub("schema=2", "schema=1") end, function(t) return t:gsub("schema=2\n", "") end,
    function(t) return t:gsub("party_id=37", "party_id=38") end,
    function(t) return t:gsub("party_generation=6", "party_generation=5") end,
    function(t) return t:gsub("x_min=0", "x_min=-1") end, function(t) return t:gsub("revision=1", "revision=1.2") end,
    function(t) return t:gsub("scene_generation=3", "scene_generation=5") end,
    function(t) return t:gsub("lease_until_ms=%d+", "lease_until_ms=" .. (wall * 1000 + 8001)) end,
}) do
    issue("hold", 1, bad)
    assert(tick(0.6).eligible and not assignment())
end
for _, members in ipairs({"101", "101,103", "9,102", "102,101", "101,101", "0101,102", "101,,102", "101,102,"}) do
    issue("hold", 1, function(t) return t:gsub("101,102", members) end)
    assert(tick(0.6).eligible and not assignment(), members)
end
-- 真人不需要认领。签约后不能替换参与者，或者套用另一个人的区间。
packet.participants = "9,101"
issue("hold", 1)
tick(0.6)
adopt(2, "paused", "coord_hold")
assert(not tick().applied and tick().applied.result == "hold")
packet.participants = "101,102"
issue("active", 2)
assert(tick(0.6).applied.result == "hold" and assignment().phase == "hold")
packet.participants = "9,101"
issue("active", 2)
assert(tick(0.6).applied.result == "hold" and assignment().phase == "hold")
issue("active", 2, function(t)
    t = t:gsub("x_min=%-669", "x_min=990"):gsub("x_max=990", "x_max=2649")
    return t:gsub("x_max_inclusive=0", "x_max_inclusive=1")
end)
tick(0.6)
assert(assignment().phase == "active" and assignment().x_min == 990)
setup()
hold()
local first = assignment()
move.applied_version = 1
assert(tick().applied == nil)
move.applied_version, move.phase, move.reason = 2, "executing", "finishing_edge"
assert(tick().applied == nil)
move.phase, move.reason = "paused", "coord_hold"
assert(tick().applied == nil)
sessions[sender].control_released = false
assert(tick().applied == nil)
sessions[sender].control_released, ctx.tick.control_release_pending = true, true
assert(tick().applied == nil)
ctx.tick.control_release_pending = false
assert(tick().applied.result == "hold" and disk():find('"x_max_inclusive":false', 1, true))
assert(disk():find('"participants":"101,102"', 1, true) and first.party_id == 37 and first.party_generation == 6)
issue("active", 2)
tick(0.6)
assert(assignment().scope_seq > first.scope_seq and assignment().terrain_left == -669)
adopt(3, "scout", "coord_entry")
assert(tick().applied.result == "positioning")
actor.x = 980
adopt(4, "fight")
assert(tick().applied.result == "active")
local original = assignment()
wall = wall + 4
issue("active", 3)
assert(tick(0.6).applied.revision == 2)
assert(assignment().scope_seq == original.scope_seq and assignment().deadline > original.deadline)
move.coord_revision = 3
assert(tick().applied.revision == 2)
combat.coord_revision = 3
assert(tick().applied.revision == 3 and disk():find('"revision":3', 1, true))
local expiry = assignment().deadline
write("coord.conf", "incomplete")
combat.mixed_targets, combat.mixed_at = "1:12,2:12", ctx.tick.time
assert(tick(0.6).applied.result == "active" and assignment().deadline == expiry)
assert(ctx.state.field_attack)
issue("release", 4)
local released = tick(0.6).applied
assert(not ctx.state.field_attack and not ctx.state.field_order, "分区释放当拍不得借用旧反馈")
assert(released.result == "released" and released.phase == "release" and released.x_min == 0 and released.revision == 4)
assert(assignment().phase == "release" and assignment().scope_seq > original.scope_seq and not facts["agent.goal.cancel"])
order.scope_seq = nil
issue("active", 5)
assert(tick(0.6).applied == released and state.active_request.request_id == "hunt-a")
issue("hold", 6)
assert(tick(0.6).applied == released)
packet.generation = 5
issue("hold", 7)
assert(tick(0.6).applied == nil and assignment().generation == 5)

-- 场景、请求和角色不变：退队、换队、名册变化或同队重入都要在读盘间隔内撤约。
for _, party in ipairs({
    {status = "none", generation = 7}, {status = "unknown", generation = 7},
    {status = "joined", id = 38, generation = 6, member_ids = {101, 102}},
    {status = "joined", id = 37, generation = 6, member_ids = {101, 9}},
    {status = "joined", id = 37, generation = 8, member_ids = {101, 102, 9}},
}) do
    active()
    local request = state.active_request
    actor.party = party
    local revoked = tick(0.01, true).applied
    assert(assignment().phase == "release" and revoked.reason == "identity_changed")
    assert(revoked.party_id == 37 and revoked.party_generation == 6 and revoked.participants == "101,102")
    order.scope_seq = nil
    packet.generation = 5
    issue("hold", 3)
    assert(tick(0.6).applied == revoked and assignment().phase == "release")
    assert(state.active_request == request and not facts["agent.goal.cancel"])
end
packet.party_generation = 8
issue("hold", 3)
assert(tick(0.6).eligible and assignment().phase == "hold" and assignment().party_generation == 8)

active()
local live = assignment()
-- 行走段心跳过期不等于会话退出。保持旧分区，但不能凭旧回执通过续租。
local movement = facts["agent.state.movement"]
facts["agent.state.movement"] = nil
wall = wall + 4
issue("active", 3)
assert(tick(0.6).eligible and assignment() == live)
assert(tick(0.6).applied.revision == 2 and assignment().deadline == live.deadline)
facts["agent.state.movement"] = movement
assert(tick(0.6).applied.revision == 2 and assignment().revision == 3)
adopt(4, "fight")
assert(tick().applied.revision == 3)
facts["agent.state.combat"] = nil
issue("release", 4)
assert(tick(0.6).applied.result == "released")
active()
live = assignment()
wall = wall - 2
issue("active", 3)
assert(tick(0.6).applied.revision == 2 and assignment() == live)
facts["agent.state.combat"] = nil
assert(tick(1, true).eligible and assignment() == live)
assert(tick(6, true).applied.result == "expired" and assignment().phase == "release")
assert(state.active_request.kind == "hunt" and not facts["agent.goal.cancel"])
active()
wall = wall + 7
issue("active", 3)
assert(tick(0.6).applied.result == "expired" and assignment().phase == "release")
active()
order.reason = "band_unreachable"
assert(tick().applied.reason == "band_unreachable" and state.active_request.kind == "hunt")
active()
sessions[state.sessions["agent:scheduler"].session_id].status = "completed"
assert(tick(1).applied.reason == "identity_changed" and assignment().phase == "release")
setup()
fail_publish = true
issue("hold", 1)
assert(tick().applied.reason == "publish_failed" and not assignment())
fail_publish = false
assert(tick().applied.result == "rejected" and assignment().phase == "release")
active()
state.maintenance = {handoff = {}, pet = {done = true}, report = {}}
local maintenance = require("lib.agent.maintenance")
local release = maintenance.release
maintenance.release = function() return {done = true} end
assert(tick().applied.reason == "local_override" and assignment().phase == "release")
maintenance.release = release
active()
actor.hp = 30
assert(tick().applied.reason == "safety_exit" and assignment().phase == "release")
active()
issue("active", 3)
write("queue/slot1.cmd", "id=stop" .. math.random(1, 2147483647) .. "\nkind=stop\nttl=0\nsource=cli\n")
assert(tick(0.6).applied.reason == "local_override" and not state.active_request)
assert(assignment().phase == "release" and facts["agent.goal.cancel"].value.request_id == "hunt-a")
active()
actor.hp = 0
local stopped = tick().applied
assert(stopped.reason == "safety_exit" and state.return_hunt and assignment().phase == "release")
assert(not state.return_hunt.coordination and not state.return_hunt.scope_seq)
actor.hp, world.scene_generation = 90, 4
ctx.game.player = {status = function() return {slots = {transaction = {}}} end}
tick(0.2)
tick(0.2)
assert(state.active_request and state.active_request.request_id ~= "hunt-a" and state.active_request.scene_generation == 4)
assert(ctx.state.coordination.applied == stopped and stopped.request_id == "hunt-a" and stopped.scene_generation == 3)

-- 继续用兼容的 hold/release；只有新端核对地形和实际站位后才可回执平台 active。
local function platform_hold()
    setup()
    ctx.scene.terrain.navigation = dofile("bot/test/fixtures/synthetic.lua").navigation
    hold()
    local sample = tick()
    assert(sample.platform_version == 1 and sample.terrain_version and not sample.applied)
    assert(tick().applied.result == "hold")
    return sample.terrain_version
end
local function assign_platform(revision, version, platforms, extra)
    issue("active", revision, function(text)
        local base = text:gsub("schema=2", "schema=3"):gsub("x_[%a_]+=[^\n]+\n", ""):gsub("assist_px=20\n", "")
        return base .. "terrain_version=" .. version .. "\nplatforms=" .. platforms .. "\n" .. (extra or "")
    end)
    return tick(0.6)
end
-- 建议不免除认领、双执行体回执和地形校验，不以角色所在区间判断到位。
setup()
hold()
assert(not tick().applied and tick().applied.result == "hold")
for _, bad in ipairs({"0", "2", "true", "01", "1\nadvisory=1"}) do
    packet.advisory = bad
    issue("active", 2)
    assert(tick(0.6).applied.result == "hold" and assignment().phase == "hold")
end
packet.advisory, actor.x = 1, 1500
issue("active", 2)
assert(not tick(0.6).applied and assignment().advisory == true)
adopt(3, "fight")
combat.coord_revision = 1
assert(not tick().applied)
combat.coord_revision, move.applied_version = 2, 2
assert(not tick().applied)
move.applied_version = 3
assert(tick().applied.result == "active" and state.coord.applied.advisory == true)
assert(disk():find('"advisory":true', 1, true))
issue("release", 3)
assert(tick(0.6).applied.result == "active", "撤销不得夹带建议标志")
packet.advisory = nil
issue("active", 3)
assert(tick(0.6).applied.reason == "bounds_conflict", "同一代续约不能把建议切成硬范围")
assert(assignment().phase == "release" and assignment().advisory == nil)
local version = platform_hold()
assert(not assign_platform(2, version, "1:0:95", "advisory=1\n").applied)
adopt(3, "fight")
assert(tick().applied.result == "active" and state.coord.applied.advisory == true)
assert(tick(8).applied.result == "expired" and not assignment().advisory)
platform_hold()
assert(assign_platform(2, "t1-00000000", "1:0:95", "advisory=1\n").applied.reason == "bounds_conflict")
version = platform_hold()
assert(assign_platform(2, version, "1:0:95", "x_min=0\n").applied.result == "hold")
assert(assign_platform(2, version, "1:0:95,2:100:150").applied == nil)
assert(assignment().phase == "active" and assignment().platforms == "1:0:95,2:100:150" and not assignment().x_min)
adopt(3, "fight")
actor.x, actor.y, actor.on_ground = 90, 100, false
assert(tick().applied.result == "positioning")
actor.on_ground, actor.y = true, 120
assert(tick().applied.result == "positioning")
actor.y = 100
local applied = tick().applied
assert(applied.result == "active" and applied.terrain_version == version and applied.platforms == assignment().platforms)
assert(disk():find('"platform_version":1', 1, true) and disk():find('"platforms":"1:0:95,2:100:150"', 1, true))
assign_platform(3, version, applied.platforms)
adopt(3, "fight")
assert(tick().applied.revision == 3 and tick().applied.result == "active")
assert(assign_platform(4, version, "1:0:94").applied.reason == "bounds_conflict" and assignment().phase == "release")
for _, malformed in ipairs({"2:90:150", "1:50:20", "1:0:50,1:55:95", "1:0:30,", "5:0:20", "1:00:2"}) do
    version = platform_hold()
    assert(assign_platform(2, version, malformed).applied.reason == "bounds_conflict", malformed)
    assert(assignment().phase == "release" and state.active_request.kind == "hunt" and not assignment().platforms)
end
platform_hold()
assert(assign_platform(2, "t1-00000000", "1:0:95").applied.reason == "bounds_conflict")
version = platform_hold()
assign_platform(2, version, "1:0:95")
ctx.scene.terrain.status = "unavailable"
assert(tick().applied.reason == "bounds_conflict" and assignment().phase == "release")
version = platform_hold()
assign_platform(2, version, "1:0:95")
issue("release", 3)
assert(tick(.6).applied.result == "released" and assignment().phase == "release")
for _, exit in ipairs({"party", "map", "hp", "lease"}) do
    version = platform_hold()
    assign_platform(2, version, "1:0:95")
    adopt(3, "fight")
    assert(tick().applied.result == "active")
    if exit == "party" then actor.party = {status = "none", generation = 7}
    elseif exit == "map" then world.scene_generation = 4
    elseif exit == "hp" then actor.hp = 30
    else wall = wall + 8 end
    local result = tick(.1, true).applied
    assert(result.result == (exit == "lease" and "expired" or "rejected") and assignment().phase == "release", exit)
    if exit == "hp" then assert(result.reason == "safety_exit") end
    assert(tick(.6, true).applied == result and not state.coord.live)
end
print("coordination: ok")
