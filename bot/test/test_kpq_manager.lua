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
    state = {bot_root = arg[1] or "tmp/bot-test-build"}, plugin_root = "bot", plugin_package_root = "bot",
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
    events = {}
    local run = require("lib.kpq.run")
    local stopped = "我退券时停了，还没换证。请检查弹窗和背包，别重复丢券。"
    assert(forward("外人", stopped) and forward("队长", stopped))
    assert(run.step(worker, worker.state, state.kpq.binding, true) and not next(q.coupon_stopped))
    q.gathered[33], q.received[33] = nil, nil
    assert(forward("队友", stopped) and run.step(worker, worker.state, state.kpq.binding, true))
    assert(q.coupon_stopped[33] and not q.gathered[33] and not q.received[33])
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
-- 留守限制不撤销本局过门、领奖或内拉退场的授权。
for _, map in ipairs({103000801, 103000804, 103000805, 103000890}) do
    w.map_id, w.scene_generation = map, w.scene_generation + 1
    tick()
    assert(state.kpq.session.session_id == id and facts["agent.kpq"].value.worker == id)
end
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

-- 有钱、缺药、具备商店资料：真实维护逻辑在城里应启动补给，仍在副本则不能接管。
ctx.agent_maintenance = true
c.party.leader_id, c.status, c.mesos_checksum_valid = 71, "ok", true
ctx.game.inventory.capacities, ctx.game.inventory.equipped = {["2"] = 24}, {}
require("lib.agent.supply_catalog").read = function()
    return {shops = {{map_id = 260000000, npc_id = 11, items = {2000001, 2000003, 2030000}}}, items = {
        {item_id = 2000001, req_level = 0, stack_max = 100, recovery = {hp = 100, mp = 0, hpR = 0, mpR = 0}},
        {item_id = 2000003, req_level = 0, stack_max = 100, recovery = {hp = 0, mp = 50, hpR = 0, mpR = 0}},
        {item_id = 2030000, stack_max = 100},
    }}
end
local function restart()
    state, ctx.state = manager.new(), {bot_root = ctx.state.bot_root}
end
local function stay_inside()
    ctx.tick.time = ctx.tick.time + 2
    tick()
    assert(not state.kpq and not state.maintenance.job and not state.maintenance.handoff, "仍在副本，不得启动补给")
    assert(facts["agent.goal.request"].value.kind == "maintenance", "不得启动待机避险或旧路线")
end
local whisper, changed
ctx.chat.info = function() return {channel = 2} end
ctx.chat.whisper = function(_, text) whisper = text; return true end
ctx.chat.change_channel = function(channel) changed = channel; return true end
restart()
c.mesos = 0
id = assert(enter())
message("队长", "#频道 2")
assert(whisper == "已在频道 2")
message("队长", "#频道 3")
assert(not changed and whisper:find("副本"))
message("队长", "#补给")
assert(state.kpq and whisper:find("补给未完成") and whisper:find("副本"))
commands = {{kind = "follow", id = "absent", _ok = true, target = "外人"}}
tick()
assert(state.kpq and replies.absent._reason == "kpq_exit_forbidden")
chat = {{channel = "party", sender = "队长", text = "#停止", created_ms = 3000, id = "stop3"}}
commands = {
    {kind = "supply", id = "stock", _ok = true, created_ms = 3001},
    {kind = "move", move_kind = "map", target = "260000000", id = "away", _ok = true, created_ms = 3002},
}
stay_inside()
assert(sessions[id].status == "cancelled" and ctx.state.kpq.reason == "cancelled")
assert(replies.stock._reason == "kpq_exit_forbidden" and replies.away._reason == "kpq_exit_forbidden")
c.mesos = 50000
stay_inside()
commands = {{kind = "follow", id = "here", _ok = true, target = "队友"}}
tick()
assert(replies.here._ok and facts["agent.goal.request"].value.kind == "follow")
local absent = table.remove(scene.players, 1)
stay_inside(); stay_inside()
assert(not state.follow and state.follow_report.reason == "kpq_exit_forbidden")
table.insert(scene.players, 1, absent)

restart()
c.mesos, w.map_id = 50000, 103000800
stay_inside()
for _, map in ipairs({103000801, 103000802, 103000803, 103000804, 103000805, 103000890}) do
    w.map_id, w.scene_generation = map, w.scene_generation + 1
    stay_inside()
end
w.ready, w.map_id = false, 103000000
stay_inside()
w.ready, w.map_id = true, nil
stay_inside()
w.ready, w.map_id = true, 103000000
message("队长", "#频道 3")
assert(changed == 3)
assert(state.maintenance.job.kind == "supply" and state.maintenance.job.auto)
-- 补给已在城内启动，此时直接进场不能继承旧的跨图任务。
w.map_id, w.scene_generation = 103000800, w.scene_generation + 1
stay_inside()

restart()
c.mesos = 0
id = assert(enter())
c.mesos = 50000
session = sessions[id]
session.accepted_return_reason = {map_id = w.map_id, phase = "collect", coupons = 12}
tick()
assert(ctx.state.kpq.phase == "collect")
session.reason, session.return_reason, session.control_released = "script_failed", "coupon_drop_unconfirmed", false
session.accepted_return_reason.say, session.accepted_return_reason.number = notice, 2
local before = #sent
tick(); tick()
assert(ctx.state.kpq.phase == "waiting_release" and ctx.state.kpq.reason == "coupon_drop_unconfirmed")
assert(state.kpq.session.session_id == id and session.status == "running" and #sent == before + 1)
assert(sent[#sent] == "我退券时停了，还没换证。请检查弹窗和背包，别重复丢券。")
session.status = "failed"
tick()
assert(state.kpq and ctx.state.kpq.phase == "waiting_release")
session.control_released = true
tick()
assert(not state.kpq and ctx.state.kpq.phase == "stopped" and ctx.state.kpq.reason == "coupon_drop_unconfirmed")
assert(#sent == before + 1)
stay_inside()
w.map_id = 103000000
tick()
assert(state.maintenance.job.kind == "supply" and state.maintenance.job.auto)

-- 未获副本托管权限也可以使用背包中的药，不得为买药离场。
restart()
blocked, c.mesos = "quest", 0
assert(not enter())
blocked, c.mesos, c.hp = nil, 50000, 10
ctx.game.inventory.items = {{inventory_type = 2, item_id = 2000001, slot = 1, quantity = 2}}
local used
ctx.game.player.use_item = function(item) used = item; return true end
stay_inside()
assert(used == 2000001)

-- 退场后重启主控，队长已经回城。允许跟随，但不能启用场外补给或把退场当作通关。
do
    restart()
    c.hp, c.mesos, c.action_idle, c.x, c.y = 390, 0, true, -671, 153
    local old_party, old_players = c.party, scene.players
    c.party, scene.players = {status = "none"}, {}
    local function start_return()
        w.map_id, w.scene_generation = 103000890, w.scene_generation + 1
        stay_inside()
        message("队长", "#跟随")
        assert(whisper == "跟随请求已受理：队长", whisper)
        tick()
        local returning = assert(state.kpq.session.session_id)
        assert(not state.maintenance.job and not state.follow)
        local entry = assert(load(sessions[returning].source))()
        local exit = {game = ctx.game, shared = ctx.shared, state = {}, events = ctx.events,
            tick = {time = 1, script_id = returning, session_status = ctx.tick.session_status}}
        direction = nil
        assert(entry.main(exit) == true and direction == "left")
        return entry, exit, sessions[returning]
    end

    -- 错图后执行者已经失败，主控等放键后终止，不得接着跟随或领取奖励。
    local failed_entry, failed_exit, failed = start_return()
    w.map_id, w.scene_generation = 103000805, w.scene_generation + 1
    local wrong, reason = failed_entry.main(failed_exit)
    assert(wrong == "failed" and reason == "unexpected_map")
    failed.reason, failed.return_reason, failed.control_released = "script_failed", reason, false
    tick()
    assert(ctx.state.kpq.phase == "waiting_release" and not state.follow)
    failed.status, failed.control_released = wrong, true
    tick()
    assert(not state.kpq and not state.follow and not state.active_request)
    assert(ctx.state.kpq.phase == "stopped" and ctx.state.kpq.reason == "unexpected_map")

    -- 新的退场请求独立执行。途中改跟随对象只换目标，不重开回城对话。
    local entry, exit, done = start_return()
    assert(exit.tick.script_id ~= failed_exit.tick.script_id)
    message("队友", "#跟随")
    assert(state.kpq.session.session_id == exit.tick.script_id)
    w.map_id, w.scene_generation = 103000000, w.scene_generation + 1
    local result, why = entry.main(exit)
    assert(result == "done" and why == "returned")
    done.reason, done.return_reason, done.control_released = "script_returned", why, false
    tick()
    assert(not state.follow and state.kpq)
    done.status, done.control_released = "completed", true
    c.party, scene.players = old_party, old_players
    tick(); tick()
    assert(not state.kpq and state.follow and state.active_request.target == "队友")
    assert(state.follow.leg.target_id == 33 and ctx.state.kpq.phase ~= "completed")
    message("队友", "#停止")
end

-- 关卡和奖励图仍不能离场。已到退场图但没有跨图授权也不能借用内拉。
do
    restart()
    for _, map in ipairs({103000800, 103000801, 103000802, 103000803, 103000804, 103000805}) do
        w.map_id = map
        message("场外", "#跟随")
        assert(whisper:find("不能离开副本") and not state.follow and not state.kpq)
    end
    w.map_id, blocked = 103000890, "travel"
    message("场外", "#跟随")
    assert(whisper:find("已关闭跨图") and not state.follow and not state.kpq)
    blocked = nil
    message("队友", "#跟随")
    assert(state.follow and state.follow.leg.target_id == 33 and not state.kpq)
    local target = table.remove(scene.players, 1)
    scene.players_complete = false
    tick()
    assert(state.follow and not state.kpq)
    scene.players_complete = true
    tick(); tick()
    local returning = assert(state.kpq.session.session_id)
    message("队友", "#停止")
    assert(not state.kpq and sessions[returning].status == "cancelled")
    table.insert(scene.players, 1, target)
    w.map_id = 103000000
    tick()
    assert(not state.follow and not state.active_request)
end

-- 原副本执行者正在回城，收到命令只替换后续跟随，不能重开第二个内拉对话。
do
    restart()
    local original = assert(enter())
    w.map_id, w.scene_generation = 103000890, w.scene_generation + 1
    local target = table.remove(scene.players, 1)
    message("队友", "#跟随")
    assert(whisper == "跟随请求已受理：队友" and state.kpq.session.session_id == original)
    w.map_id, w.scene_generation = 103000000, w.scene_generation + 1
    sessions[original].status, sessions[original].return_reason = "failed", "left_early"
    table.insert(scene.players, 1, target)
    tick(); tick()
    assert(state.follow and state.follow.leg.target_id == 33 and ctx.state.kpq.reason == "left_early")
    message("队友", "#停止")
end
-- 同局原生会话保存最后一次有效进度；新管理脚本同样须先等旧执行者结束放键。
do
    local checkpoint = require("lib.kpq.checkpoint")
    local protocol = require("lib.kpq.protocol")
    local sessions_read = ctx.tick.session_status
    local function copy(value)
        if type(value) ~= "table" then return value end
        local mapped = {}
        for key, v in pairs(value) do
            mapped[type(key) == "number" and ("%.6f"):format(key) or key] = copy(v)
        end
        return mapped
    end
    ctx.tick.session_status = function(key) return copy(sessions_read(key)) end
    ctx.shared.publish = function(topic, value)
        facts[topic] = {value = value, session_id = ctx.tick.script_id}
        return true
    end
    local function controller(name)
        sessions[ctx.tick.script_id].status = "cancelled"
        restart()
        ctx.tick.script_id = name
        sessions[name] = {status = "running", control_released = true}
    end
    local function callback(key)
        local entry = assert(load(sessions[key].source))()
        local frame = {game = ctx.game, shared = ctx.shared, events = ctx.events, state = {},
            tick = {script_id = key, session_status = ctx.tick.session_status}}
        return function()
            frame.tick.time = ctx.tick.time
            local success, value = entry.main(frame)
            assert(success == true, tostring(value))
            sessions[key].accepted_return_reason = copy(value)
            return value, frame.state.q
        end
    end
    ctx.agent_maintenance, scene.party_events.clear = nil, false
    c.hp, c.mp, c.mesos, c.x, c.y = 400, 160, 0, -437, 121
    ctx.game.player.move, ctx.game.player.stop = idle, idle
    ctx.game.inventory.items = {{inventory_type=4, item_id=4001007, slot=7, quantity=8, drop_ref="original"}}
    ctx.game.player.npc_talk = function() error("不能重领题") end
    controller("before")
    local old = assert(enter())
    assert(checkpoint.previous(ctx) == old)
    local work = callback(old)
    local _, q = work()
    q.stage.goal, q.stage.next_report, q.ready[33] = 25, ctx.tick.time + 180, true
    local collect = work()
    assert(collect.phase == "collect" and collect.coupons == 8 and not collect.say)
    local due = q.stage.next_report
    tick()
    assert(not ctx.state.kpq.checkpoint and ctx.state.kpq.goal == 25)
    local old_start = state.kpq.start
    ctx.tick.time = ctx.tick.time + 25
    sessions[old].reason, sessions[old].control_released = "script_error", false
    tick(); tick()
    assert(ctx.state.kpq.phase == "waiting_release" and state.kpq.session.session_id == old)
    sessions[old].status = "cancelled"
    tick(); assert(state.kpq.session.session_id == old)
    sessions[old].control_released = true
    tick(); assert(ctx.state.kpq.phase == "resuming")
    tick(); tick()
    local next_id = assert(state.kpq.session.session_id)
    assert(next_id ~= old and state.kpq.start == old_start)
    local recovered = callback(next_id)
    ctx.game.dialog.dialog_open = true
    assert(recovered().phase == "waiting_window")
    ctx.game.dialog.dialog_open = false
    ctx.game.inventory.items[1].quantity = 9
    local result, restored = recovered()
    assert(result.phase == "collect" and result.goal == 25 and result.coupons == 9)
    assert(restored.ready[33] and restored.stage.next_report == due and result.say == protocol.resume)
    tick(); recovered(); tick()
    -- 退出整个管理进程又重开，原执行者随之结束。来源必须仍可由同一实例确认。
    sessions[next_id].status, sessions[next_id].return_reason = "completed", "manager_ended"
    controller("after")
    ctx.tick.time = ctx.tick.time + 20
    sessions.before.control_released = false
    tick(); tick(); assert(not state.kpq)
    sessions.before.control_released = true
    tick(); tick(); tick()
    local current = assert(state.kpq.session.session_id)
    assert(current ~= next_id and state.kpq.start == old_start)
    local again = callback(current)
    result, restored = again()
    assert(result.goal == 25 and restored.ready[33] and restored.stage.next_report == due)
    assert(result.coupons == 9 and result.phase == "collect" and checkpoint.previous(ctx) == current)
    -- 在放键和正式接手之间发停止，连同上次记录一起失效。
    sessions[current].status, sessions[current].reason = "cancelled", "cancelled"
    ctx.tick.time = ctx.tick.time + 20
    tick(); assert(ctx.state.kpq.phase == "resuming")
    message("队长", "#停止")
    assert(not state.kpq and not checkpoint.previous(ctx))
    controller("stopped")
    tick(); tick(); assert(not state.kpq)
    -- 重启主控第一拍前任还在释放，玩家此时主动停止也必须有效。
    assert(checkpoint.remember(ctx, current))
    controller("while_releasing")
    sessions.after.control_released = false
    message("队长", "#停止")
    sessions.after.control_released = true
    tick(); assert(not state.kpq and not checkpoint.previous(ctx))
    -- 旧主控放键前已撤回授权，不能使用首拍缓存的执行者编号。
    assert(checkpoint.remember(ctx, current))
    controller("withdrawn")
    sessions.after.control_released = false
    tick()
    assert(checkpoint.remember(ctx, ""))
    sessions.after.control_released = true
    tick(); tick(); assert(not state.kpq)
    -- 复用地图编号但换了场景、队伍或名册，或者旧角色凭据不可读，都不能接手。
    assert(checkpoint.remember(ctx, current))
    w.scene_generation = w.scene_generation + 1
    controller("other_scene"); tick(); assert(not state.kpq)
    w.scene_generation = w.scene_generation - 1
    c.party.generation = c.party.generation + 1
    controller("other_team"); tick(); assert(not state.kpq)
    c.party.generation = c.party.generation - 1
    c.party.member_ids[1] = 34
    controller("other_member"); tick(); assert(not state.kpq)
    c.party.member_ids[1], sessions[current] = 33, nil
    controller("new_instance"); tick(); assert(not state.kpq)
    assert(checkpoint.remember(ctx, ""))
end
print("KPQ manager: admission, interruption, party change, resume, explicit signup and map guard passed")
