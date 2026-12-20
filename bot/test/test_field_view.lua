-- 用内存文件驱动真实 B1/B2 解码和主控发布，只替换磁盘、墙钟与会话间共享边界。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local mailbox = require("lib.io")
local view = require("lib.hunt.field_view")
local band = require("lib.hunt.band")
local geometry = require("lib.hunt.geometry")
local protocol = require("lib.agent.protocol")
local commitment = require("lib.hunt.commitment")
local support = require("lib.agent.support")
local graph = {platforms = {}, walls = {}, ropes = {}, model = {stand_height = 8},
    candidates = {walk = {}, step = {}, jumpup = {}, drop = {}, rope = {}}}
for i, y in ipairs({10, 110}) do
    graph.platforms[i] = {index = i, left = -800, right = 800, segments = {-800, 800, y, y}}
end
graph.navigation = graph
local terrain = geometry.version(graph)
local c = {id = 29.0, x = 100, y = 10, hp = 500, max_hp = 500, on_ground = true,
    party = {status = "joined", id = 80.0, generation = 1.0, member_ids = {29.0, 30.0}}}
local world = {character = c, map_id = 101, scene_generation = 4, ready = true, mobs = {}, monsters_complete = true}
local p = {character_id = 30.0, x = 120, y = 110}
local scene = {players_complete = true, players = {p}}
local request = {kind = "hunt", request_id = ("r"):rep(128), character_id = c.id, map_id = 101, scene_generation = 4}
local goal = {id = ("g"):rep(128), spec = request, runtime = {graph = graph}}
local tick = {script_id = ("a"):rep(32), time = 10}
local sample = band.party(c)
sample.policy, sample.eligible, sample.sample_seq = "auto", true, 1.0
sample.request_id, sample.goal_id, sample.terrain_version = request.request_id, goal.id, terrain
sample.players_complete, sample.visible_ids = true, {30}
local state = {bot_root = "mock", coordination = sample, field_graph = graph, support_activity = "hunt",
    agent_manager = {active_request = request, condition = {}}}
local fact, size, reject
local ctx = {tick = tick, state = state, game = {character = c, scene = scene}, shared = {}}
function ctx.shared.publish(topic, value, ttl, scope)
    assert(topic == view.TOPIC and scope == "scene" and ttl > 0 and ttl <= 2500)
    size = #mailbox.encode(value)
    assert(protocol.flat(value) and size <= 1024, size)
    if reject and not value.withdrawn then return false end
    fact = {session_id = tick.script_id, scope = scope, value = value, ttl = ttl}
    return true
end
local env = {controller = tick.script_id, character = c, players = function() return scene end,
    read = function(topic) assert(topic == view.TOPIC); return fact end}
local function read(delay)
    env.real_now = tick.time + (delay or 0)
    return view.read(goal, env, world)
end

local files, opens = {}, 0
os.time = function() return 1800000000 + math.floor(tick.time) end
io.open = function(path, mode)
    opens = opens + 1
    if mode == "w" then
        assert(path == "mock/state.json.tmp")
        return {write = function(_, text) assert(not text:find("field_live", 1, true)) end, close = function() end}
    end
    assert(mode == "rb" and files[path])
    return {read = function() return files[path] end, close = function() end}
end
os.rename = function(from, to) return from == "mock/state.json.tmp" and to == "mock/state.json" end
local arrived = " peer,g1,9,arrived,2,-80,250,0,3,1"
local travel = " peer,g1,10,travel,1,-80,250,4000,2,0"
local function publish(intent, options)
    options = options or {}
    tick.time = tick.time + (options.delta or 1)
    local stamp = options.stamp or os.time() * 1000
    local header = ("v1 %s 29 101 4 80 1 %d %d\n"):format(tick.script_id, sample.sample_seq, stamp + 2500)
    local b1, b2 = header, header
    for i, id in ipairs(sample.visible_ids) do
        local key = ("%d %s %d %d %d %d %d "):format(id, options.session or ("b"):rep(32) .. id,
            options.scene or 2, options.party or 3, options.seq or sample.sample_seq + 25, stamp,
            stamp + (options.short and i == 1 and 1250 or 2500))
        b1 = b1 .. ("peer %s999 110 %s 400 500 50 50 0\n"):format(key, options.activity or "hunt")
        b2 = b2 .. ("field %s%s 1 2 -%s\n"):format(key, options.terrain or terrain, intent or "")
    end
    files["mock/support.conf"], files["mock/battlefield.conf"] = b1, options.missing and "" or b2
    local before = opens
    assert(mailbox.publish(ctx, world, tick.time, "agent"))
    local result = read()
    assert(opens == before + 3, "只允许原来两读一写")
    return result
end

local first = assert(publish(arrived))
local peer = first.peers["30"]
assert(not first.peers["29"] and first.sequence == 2 and peer.sequence == 26 and peer.session_id)
assert(peer.x == 120 and peer.y == 110 and peer.platform == 2)
assert(peer.observed_ms == os.time() * 1000 and peer.expires_ms == peer.observed_ms + 2500)
assert(peer.intent.version == 9 and peer.intent.left == -80 and peer.intent.right == 250 and peer.intent.heal == 1)
assert(peer.intent.phase == "arrived" and peer.intent.damage == 3 and peer.intent.eta_ms == 0)
assert(read(0.25).wall == first.wall + 250 and not read(1.5) and fact.ttl == 1500)
local row = fact.value["30"]
fact.value["30"] = "invalid"
assert(not read())
fact.value["30"] = row:sub(1, -3)
assert(not read().peers["30"].intent)
fact.value["30"] = row
for key, value in pairs({scope = "role", session_id = "other"}) do
    local old = fact[key]; fact[key] = value; assert(not read()); fact[key] = old
end
for key, value in pairs({party_id = 3, party_generation = 2, scene_generation = 2, map_id = 5, at = "bad", wall = "bad",
    request_id = "old", goal_id = "old", character_id = 30, terrain = "other"}) do
    local old = fact.value[key]; fact.value[key] = value; assert(not read()); fact.value[key] = old
end
p.x, p.y = 175, 10
local moved = read().peers["30"]
assert(moved.x == 175 and moved.platform == 0 and not moved.intent)
p.y = 110
assert(not read(0.3), "换层后回来也不能恢复同一序号的到位承诺")
local next_view = publish(travel)
local next_peer = next_view.peers["30"]
assert(next_peer.session_id == peer.session_id and next_peer.platform == 2 and next_peer.intent.platform == 1)
local function assess(delay)
    local current = read(delay)
    return commitment.assess(next_peer.intent, current.peers, "29", {{x = 12}}, {}, current.wall, 0)
end
assert(assess(0).covered == 0 and assess(0.5).covered == 1 and assess(0.5).travel == 1)
-- 同序仅撤意向，仍保留狩猎同伴；同序旧尾部不能回填。
local same = {seq = next_peer.sequence, stamp = next_peer.observed_ms, delta = 0.125}
state.force_publish = true
local withdrawn = publish(nil, same).peers["30"]
assert(not withdrawn.intent and withdrawn.session_id == next_peer.session_id)
assert(withdrawn.expires_ms <= next_peer.expires_ms and fact.ttl == 1375)
state.force_publish = true
assert(not publish(travel, same).peers["30"].intent and fact.ttl == 1250)
assert(publish(arrived:gsub("g1", "g2"), {}).peers["30"].session_id ~= withdrawn.session_id)
assert(not publish(arrived, {seq = 1}))
assert(not publish(arrived, {missing = true}) and not publish(arrived, {terrain = "other"}))
assert(not publish(arrived, {activity = "idle"}) and not publish(arrived, {activity = "busy"}))
assert(not publish(" invalid").peers["30"].intent)
local previous = publish(arrived).peers["30"]
for _, options in ipairs({{scene = 3}, {scene = 3, party = 4}, {session = "another", seq = 1}}) do
    local current = publish(arrived, options).peers["30"]
    assert(previous.session_id ~= current.session_id)
    previous = current
end
scene.players = {}
assert(not read())
scene.players = {p}
assert(not read() and publish(arrived))
scene.players_complete = false
assert(not read())
scene.players_complete = true
assert(not read() and publish(arrived))
scene.players = {p, p}
assert(not read())
scene.players = {p}
assert(not read() and publish(arrived))

local function recheck()
    tick.time = tick.time + 0.125
    local before, seq = opens, sample.sample_seq
    assert(mailbox.publish(ctx, world, tick.time, "agent"))
    assert(opens == before and seq == sample.sample_seq)
    return read()
end
local seen = recheck().peers["30"]
sample.visible_ids = {}
assert(not recheck() and fact.value.withdrawn)
sample.visible_ids = {30}
assert(not publish(arrived, {seq = seen.sequence, stamp = seen.observed_ms}), "重入不接受同一份旧样本")
assert(publish(arrived))
files["mock/support.conf"] = ""
support.receive(ctx, world, sample, "mock", tick.time, os.time() * 1000, true)
assert(not recheck() and fact.value.withdrawn)
assert(publish(arrived))
state.support_activity = "busy"
assert(not recheck() and fact.value.withdrawn)
state.support_activity = "hunt"
assert(publish(arrived))
reject = true
assert(not publish(arrived) and fact.value.withdrawn)
reject = false

-- 六人满队。不同来源分别截止，局部失效不覆盖同拍的其它人。
for id = 2000000001, 2000000004 do
    table.insert(c.party.member_ids, id)
    table.insert(sample.party_member_ids, id)
    table.insert(sample.visible_ids, id)
    table.insert(scene.players, {character_id = id, x = 140, y = 110})
end
local full = publish(" peer,g2,2147483647,travel,1,-32768,-32368,60000,15,1", {short = true, seq = 2147483647})
for _, id in ipairs(sample.visible_ids) do assert(full.peers[tostring(id)].intent.version == 2147483647) end
local partial = read(0.25)
assert(not partial.peers["30"] and partial.peers["2000000001"])
print("field_view ok: five peers, " .. size .. " bytes")
