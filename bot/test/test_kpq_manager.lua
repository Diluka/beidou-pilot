-- 从真实主控入口推进，替代的是原版身份、邮箱、共享事实和会话调度边界。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local box = require("lib.io")
local commands, chat, replies, facts, sessions = {}, {}, {}, {}, {}
box.poll = function() local r = commands; commands = {}; return r end
box.publish = function() return true end
box.event = function() end
package.loaded["lib.receipts"] = {offer = function(_, command) replies[command.id] = command end}
local manager = require("lib.agent.manager")
local c = {id = 42, name = "Bot", x = 545, y = 110, on_ground = true, hp = 390, max_hp = 400, mp = 150, max_mp = 160,
    physics = {velocity = {x = 0}}, level = 28, job = 100, party = {status = "joined", id = 19, generation = 2,
        leader_id = 71, member_ids = {33, 42, 71}}}
local w = {map_id = 103000000, ready = true, scene_generation = 4}
local scene = {monsters = {}, npcs = {}, players_complete = true, drops = {},
    players = {{name = "队友", character_id = 33, x = 20, y = 20}, {name = "队长", character_id = 71, x = 545, y = 110}},
    party_events = {clear = false, wrong = 0, pickups = {}}}
local function idle() return true end
local ctx = {
    state = {bot_root = "tmp/bot-test-build/kpq-manager"}, plugin_root = "bot", plugin_package_root = "bot",
    game = {world = w, character = c, scene = scene, inventory = {status = "ok", checksums_valid = true, unavailable = {}, items = {}},
        player = {status = function() return {slots = {item = {}}} end, stop = idle, pickup = idle, jump = idle, skill = idle, move = idle}, dialog = {}, log = idle},
    chat = {poll = function() local batch = chat; chat = {}; return batch end, whisper = idle, party = idle},
    tick = {time = 0, script_id = "main", session_status = function(id) return sessions[id] end},
    shared = {publish = function(topic, value) facts[topic] = {value = value, session_id = "main"}; return true end,
        read = function(topic) return facts[topic] end},
    events = {publish = idle, poll = function() return {events = {}} end},
    plugins = {start = function(id, source)
        sessions[id] = {status = "running", control_released = true, source = source}; return id
    end, stop = function(id) sessions[id].status = "cancelled"; return true end},
}
sessions.main = {status = "running"}
local state = manager.new()
local function tick()
    ctx.tick.time = ctx.tick.time + 0.15
    assert(manager.step(ctx, state))
end
local function enter()
    w.map_id, w.scene_generation = 103000000, w.scene_generation + 1
    tick()
    w.map_id, w.scene_generation = 103000800, w.scene_generation + 1
    tick(); tick()
    return state.kpq and state.kpq.session.session_id
end
local settings = require("lib.config")
local enabled = settings.enabled
local blocked
settings.enabled = function(root, key) return key ~= "advance" and key ~= "sp" and key ~= blocked and enabled(root, key) end
for _, key in ipairs({"party", "coordination", "chat", "quest", "rewards", "travel", "hunt"}) do
    blocked = key
    assert(not enter())
    blocked = nil
    tick()
    assert(not state.kpq)
end
commands = {{kind = "follow", id = "follow1", _ok = true, target = "队长"}}
local id = assert(enter())
assert(not state.active_request and state.kpq.previous.target == "队长")
assert(facts["agent.goal.request"].value.kind == "maintenance")
-- 实际插件源码必须可装载，且观察到同队同场前不能领取题目。
local plugin = assert(load(sessions[id].source))()
local worker = {game = ctx.game, state = {}, events = ctx.events, shared = ctx.shared,
    tick = {time = 1, script_id = id, session_status = ctx.tick.session_status}}
scene.players_complete = false
local ok, status = plugin.main(worker)
assert(ok == true and status.phase == "entering")
scene.players_complete = true
-- 在场发言由主控识别，再由执行会话按本局名册、场景和角色消费。
do
    local kpq = require("lib.agent.kpq")
    local events = {}
    local original = ctx.events
    ctx.events = {
        publish = function(topic, value)
            for _, v in pairs(value) do assert(type(v) ~= "table", "事件只支持浅层字段") end
            events[#events + 1] = {source = "main", topic = topic, value = value}
        end,
        poll = function() return {events = events} end,
    }
    worker.events = ctx.events
    local function forward(sender, text)
        return kpq.forward(ctx, state, {sender = sender, text = text})
    end
    for _, text in ipairs({
        "废都的优惠券怎么换通行证？", "优惠券收齐了，下一步呢？", "通行证已落地，队长请捡。",
        "队长，请到克鲁特身边站好，我把通行证交给你。", "大家站稳了，请队长双击克鲁特检查。",
        "废都第2次检查，站位不对，换一组。", "我已到克鲁特身边，带了11张通行证。",
    }) do assert(forward("队友", text) == false) end
    assert(#events == 0)
    assert(forward("队长", "这局废都我来自动带队，大家按题收券。"))
    assert(forward("队友", "优惠券收齐了，我继续帮忙。"))
    assert(forward("队友", "我已到克鲁特身边，带了1张通行证。"))
    assert(forward("队友", "通行证已经由队长捡起。"))
    assert(forward("外人", "我已到克鲁特身边，带了10张通行证。"))
    assert(#events == 5)
    ok, status = plugin.main(worker)
    assert(ok == true and status.phase == "question")
    local q = worker.state.q
    assert(q.bot_leader and q.ready[33] and q.gathered[33] == 1 and q.received[33])
    assert(next(q.gathered) == 33 and not next(q.gathered, 33))
    ctx.events, worker.events = original, original
end
-- 交证后玩家已开门，不能等到下一次交接才把事务槽让给走门。
local released, moved = false, false
ctx.game.player.stop = function(scope) released = scope == "owned"; return true end
ctx.game.player.move = function(dir) if dir then assert(released); moved = true end; return true end
scene.party_events.clear = true
c.x = 480
assert(plugin.main(worker) and released and not moved)
assert(plugin.main(worker) and moved)
-- 前一名仍在原图、读数不全或刚离场时，只能走到门前，不能按上。
local direction
ctx.game.player.move = function(dir) direction = dir end
c.x, c.y = 716, 115
-- 首位队员只等本人站稳。不能让他等还在队尾的其他人先走。
do
    local run, s = require("lib.kpq.run"), {}
    local b = {actor = 33, party = 19, leader = 71, generation = 2, roster = "33,42,71"}
    local first = {game = ctx.game, events = ctx.events, tick = {time = 1, script_id = id}}
    c.id, scene.players[1].character_id = 33, 42
    assert(run.step(first, s, b))
    assert(run.step(first, s, b) and not direction)
    first.tick.time = 1.35
    assert(run.step(first, s, b) and direction == "up")
    c.id, scene.players[1].character_id = 42, 33
end
assert(plugin.main(worker) and not direction)
local first_peer = table.remove(scene.players, 1)
scene.players_complete = false
worker.tick.time = 3
assert(plugin.main(worker) and not direction)
scene.players_complete = true
worker.tick.time = 3.5
assert(plugin.main(worker) and not direction)
worker.tick.time = 4.1
assert(plugin.main(worker) and not direction)
-- 先前从最后一次缺读计时，4.1 就会放行，实际从第一帧完整缺席算仅过去 0.6 秒。
scene.players_complete, worker.tick.time = false, 5.4
assert(plugin.main(worker) and not direction)
scene.players_complete, worker.tick.time = true, 6
assert(plugin.main(worker) and not direction)
worker.tick.time = 7.9
assert(plugin.main(worker) and not direction)
worker.tick.time = 8.1
assert(plugin.main(worker) and direction == "up")
table.insert(scene.players, 1, first_peer)
scene.party_events.clear, c.x = false, 545
chat = {{channel = "party", sender = "队长", text = "#停止", created_ms = 2345, id = "stop1"}}
commands = {{kind = "kpq", id = "wrong_map", _ok = true, created_ms = 2346}}
tick(); tick()
assert(not replies.wrong_map._ok and replies.wrong_map._reason == "kpq_leader_required")
assert(not state.kpq and sessions[id].status == "cancelled" and not state.active_request)
assert(plugin.main(worker) == "done")
-- 仅换队长不改变队伍代次，仍须撤销当局，不能沿用原交接对象。
id = assert(enter())
c.party.leader_id = 33
tick(); tick()
assert(not state.kpq and sessions[id].status == "cancelled")
c.party.leader_id = 71
id = assert(enter())
commands = {{kind = "follow", id = "follow2", _ok = true, target = "队友"}}
tick(); tick()
assert(not state.kpq and state.active_request.target == "队友" and sessions[id].status == "cancelled")
id = assert(enter())
w.map_id = 103000000
local teammate = table.remove(scene.players, 1)
sessions[id].status, sessions[id].return_reason = "completed", "home"
tick()
assert(not state.kpq and state.active_request.target == "队友")
-- 队友还在奖励图时不能经普通门户找人。城内领奖续启也要保留同一个等待期限。
tick()
local saved = require("lib.serialize")(state.active_request)
local follow = require("lib.agent.follow")
for _, field in ipairs({"deadline", "scene", "party", "generation"}) do
    local old = assert(load(saved, "@follow-receipt", "t", {}))()
    old.regroup[field] = 0
    follow.start(ctx, state, old)
    tick()
    assert(not old.regroup and state.follow.missing_at and state.follow_report.phase == "waiting_observation")
end
local resumed = assert(load(saved, "@follow-receipt", "t", {}))()
follow.start(ctx, state, resumed)
tick()
ctx.tick.time = ctx.tick.time + 55
tick()
assert(state.follow_report.phase == "waiting_party" and not state.follow.query and not state.follow.leg)
assert(facts["agent.goal.request"].value.kind == "maintenance")
table.insert(scene.players, 1, teammate)
tick()
assert(not resumed.regroup and state.follow.leg.target_id == 33 and state.follow_report.phase == "tracking")
-- 新一局等待重逢时仍能停下，队友后来回城也不会重启。
id = assert(enter())
w.map_id = 103000000
table.remove(scene.players, 1)
sessions[id].status, sessions[id].return_reason = "completed", "home"
tick(); tick()
assert(state.follow_report.phase == "waiting_party")
commands = {{kind = "stop", id = "stop2", _ok = true}}
tick()
table.insert(scene.players, 1, teammate)
tick()
assert(not state.follow and not state.active_request)
-- 城内真人队长不接受代报名；纯 Bot 队长明确请求且在拉克里斯身边时才接受。
local function signup()
    commands = {{kind = "kpq", id = "signup", _ok = true}}
    tick()
    return replies.signup._ok
end
assert(not signup())
local sent = {}
ctx.chat.party = function(text, meta)
    assert(meta.source == "coordination")
    sent[#sent + 1] = text
    return true
end
local function message(sender, text)
    chat = {{channel = "party", sender = sender, text = text}}
    tick()
end
local check, ready = "废都准备报名，请队员确认等级。", "废都等级符合要求，我准备好了。"
message("队友", check)
c.level = 31
message("队长", check)
assert(#sent == 0 and not state.kpq)
c.level = 28
message("队长", check)
assert(#sent == 1 and sent[1] == ready and not state.kpq)
c.party.leader_id = c.id
scene.npcs = {{template_id = 9020000, x = 540, y = 110}}
scene.players[1].level = 3 -- 真实同伴本人是 30 级，不能信任其他客户端的等级读数
tick()
assert(not state.kpq and signup())
tick()
assert(state.kpq.binding.signup and state.kpq.binding.leader == c.id)
assert(sent[2] == check and not state.kpq.session.session_id)
message("外人", ready)
message("队友", ready)
message("队友", ready)
assert(not state.kpq.session.session_id)
message("队长", ready)
assert(state.kpq.session.session_id)
local notice = "通行证已落地，队长请捡。"
local session = sessions[state.kpq.session.session_id]
session.accepted_return_reason = {map_id = w.map_id, say = notice, number = 1}
tick()
assert(sent[3] == notice and state.kpq.binding.ack == 1)
session.accepted_return_reason = nil
-- 机器人队长在名册中排第二位，也必须等最后一名队员离场。前人未过门时超时停手。
worker.tick.script_id = state.kpq.session.session_id
local peers = scene.players
w.map_id, c.x, scene.party_events.clear = 103000800, 716, true
for _, timeout in ipairs({true, false}) do
    worker.state, worker.tick.time, scene.players = {}, 10, peers
    assert(plugin.main(worker))
    scene.players = {peers[2]}
    worker.tick.time = 13
    assert(plugin.main(worker) and not direction)
    if timeout then
        worker.tick.time = 71
        local outcome, reason = plugin.main(worker)
        assert(outcome == "failed" and reason == "gate_queue_timeout" and not direction)
    else
        scene.players, worker.tick.time = {}, 14.1
        assert(plugin.main(worker) and not direction)
        -- 上一人换图实测约一秒才见到首帧；若旧图重新见到前人，不能沿用之前的窗口。
        scene.players, worker.tick.time = {peers[2]}, 15.3
        assert(plugin.main(worker) and not direction)
        scene.players, worker.tick.time = {}, 15.5
        assert(plugin.main(worker) and not direction)
        worker.tick.time = 17.4
        assert(plugin.main(worker) and not direction)
        worker.tick.time = 17.6
        assert(plugin.main(worker) and direction == "up")
        worker.tick.time = 18
        assert(plugin.main(worker) and not direction)
        worker.tick.time = 23
        local outcome, reason = plugin.main(worker)
        assert(outcome == "failed" and reason == "gate_not_confirmed" and not direction)
    end
end
w.map_id, c.x, scene.party_events.clear, scene.players = 103000000, 545, false, peers
blocked = "party"
tick()
assert(not state.kpq and ctx.state.kpq.reason == "party_disabled")
blocked = nil
assert(signup())
tick()
ctx.tick.time = ctx.tick.time + 11
tick()
assert(not state.kpq and ctx.state.kpq.reason == "kpq_member_not_ready")
print("KPQ manager: admission, interruption, party change, resume and explicit signup passed")
