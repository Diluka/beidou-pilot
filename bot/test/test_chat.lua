-- 真实主控、文件邮箱、服务固定槽；客户端收发与角色观察使用本地样本。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local manager = require("lib.agent.manager")
local root = assert(arg[1])
local function write(name, data)
    local file = assert(io.open(root .. "/" .. name, "wb"))
    assert(file:write(data))
    assert(file:close())
end
local function read(name)
    local file = assert(io.open(root .. "/" .. name, "rb"))
    local data = file:read("a")
    file:close()
    return data
end
write("config.conf", "target_job=232\nresident_rewards_enabled=0\n")
local inbox, replies, facts, channel, revives = {}, {}, {}, nil, 0
local last_meta
local actor = {id=42, name="Bot", level=72, job=231, hp=100, max_hp=100, mp=90, max_mp=100, skills={}, x=1, y=2}
local context = {
    state = {bot_root=root}, plugin_root="bot", plugin_package_root="bot",
    plugins = {start=function(id) return id end}, events = {publish=function() end},
    tick = {time=0, script_id="main", session_status=function() return {status="running",control_released=true} end},
    shared = {publish=function(k,v) facts[k] = v; return true end,
        read=function(k) if facts[k] then return {value=facts[k]} end end},
    game = {
        character=actor, scene={players={}, npcs={}, monsters={}},
        world={instance_id="test-instance", ready=true, map_id=100, scene_generation=1},
        player={
            revive=function() revives = revives + 1; return true end,
            status=function() return {slots={transaction={feedback_session_id="main", reason="revive_request_dispatched"}}} end,
        },
    },
    chat = {
        poll = function() local batch = inbox; inbox = {}; return batch end,
        whisper = function(name, line, meta)
            last_meta = meta
            replies[#replies+1] = name .. ":" .. line
            return true
        end,
        info = function() return {channel=1, map_name="村庄"} end,
        change_channel = function(n) channel=n; return true end,
    },
}
local state = manager.new()
local function message(line, sender, kind, ms)
    local created = ms or 1800000000000 + context.tick.time * 1000
    inbox[#inbox+1] = {id=("chat_%d_%d"):format(created,#inbox+1), text=line, bytes=#line, sender=sender or "Alice",
        channel=kind or "whisper", created_ms=created, party_generation=kind == "party" and actor.party and actor.party.generation or nil}
end
local function tick()
    replies = {}
    context.tick.time = context.tick.time + 1
    assert(manager.step(context, state))
    return table.concat(replies,"\n")
end
message("#打猎", "Bob", "party")
assert(tick() == "Bob:打猎请求已受理")
local hunt = state.active_request
assert(hunt.kind == "hunt" and facts["agent.goal.request"] == hunt)
assert(read("events.jsonl"):find('"source":"chat"',1,true))
message("#跟随 Bot")
message("#过来", "Bob", "party")
message("#位置")
message("#复活")
message("#补给")
local result = tick()
assert(result:find("Alice:跟随未完成：不能跟随自己") and result:find("Bob:未知指令"))
assert(result:find("村庄") and result:find("仍然存活") and result:find("需要常驻主控"))
assert(state.active_request == hunt and revives == 0)
message("普通聊天")
message("你在哪", "Bob", "party")
message("where")
message("where")
assert(#tick() > 0 and #replies == 1 and replies[1]:find("Alice:我在村庄"))
message("#频道 20xyz")
message("#频道 1")
assert(tick():find("用法") and not channel)
message("#频道 20")
assert(tick():find("已请求") and channel == 20)
for _, selector in ipairs({"2132", "新手法师的第一次修炼"}) do
    message("#任务 " .. selector, "Bob", "party")
    assert(tick() == "Bob:聊天只支持查询任务列表，请发送 #任务")
    assert(state.active_request == hunt and not io.open(root .. "/quest/slot1.request"))
end
message("#任务")
assert(tick() == "Alice:任务列表查询已提交")
local quest = read("quest/slot1.request")
assert(quest:find("sender=Alice\nselector=\ncreated_ms=") and quest:find("run_id=chat%-test\n"))
for index=2,8 do write("quest/slot" .. index .. ".processing", "occupied") end
message("#任务")
assert(tick():find("不可用") and read("quest/slot1.request") == quest)

-- 同拍跨来源只受理最新的行为指令，旧请求也要回执；只读消息不参与竞争。
write("queue/slot1.cmd", "id=old\nsource=cli\nkind=hunt\ncreated_ms=1000\nttl=0\n")
message("#停止", "Alice", "party", 1001)
message("#帮助")
assert(tick():find("停止请求已受理") and not state.active_request)
assert(read("queue/rejected/old") == "rejected=superseded\n")
write("queue/slot2.cmd", "id=new\nsource=web\nkind=hunt\ncreated_ms=2001\nttl=0\n")
message("#stop", "Bob", "party", 2000)
assert(tick():find("Bob:停止请求已受理"))
assert(not state.active_request and read("queue/rejected/new") == "rejected=superseded\n")
message("#hunt")
message("#停下")
assert(tick():find("已被更新") and not state.active_request and facts["agent.goal.request"].kind == "idle")

-- 同一个意图：私聊默认发令者，队聊可指向第三人，回信仍只给发令者。
context.tick.script_id = ("a"):rep(32)
local scene, world = context.game.scene, context.game.world
local alice = {name="Alice", character_id=7, x=110, y=2}
local bob = {name="Bob", character_id=8, x=210, y=2}
scene.players, scene.players_complete = {alice, bob}, true
-- 无法确认能安全点击的残窗只暂停执行，先收下跟随；停止当拍撤销，迟到的旧件不能复活它。
context.game.dialog = {registered_talk_dialog_open=true}
message("#跟随", "Alice", "party", 3000)
assert(tick() == "" and not state.follow)
message("#停止", "Bob", "party", 3002)
local cancelled = tick()
assert(cancelled:find("Alice:跟随未完成：已被更新") and cancelled:find("Bob:停止请求已受理"))
message("#跟随", "Alice", "whisper", 3001)
assert(tick():find("已被更新") and not state.pending_command)
message("#跟随", "Bob", "whisper", 3003)
assert(tick() == "" and not state.follow)
context.game.dialog = nil
assert(tick() == "Bob:跟随请求已受理：Bob" and state.follow.leg.target_id == 8)
assert(tick() == "")
message("#跟随")
assert(tick() == "Alice:跟随请求已受理：Alice")
local first = facts["agent.goal.request"]
assert(first.kind == "follow" and first.target_id == 7 and first.target == "Alice")
facts["agent.state.movement"] = {request_id=first.request_id, phase="holding"}
message("#状态")
assert(tick():find("跟随 Alice") and state.follow_report.phase == "holding")
alice.x = 300
facts["agent.state.movement"].phase = "executing"
assert(tick() == "" and facts["agent.goal.request"] == first and state.follow_report.phase == "tracking")
message("#follow Bob", "Alice", "party")
message("#跟随 Alice Bob")
local swapped = tick()
assert(swapped:find("用法") and swapped:find("Alice:跟随请求已受理：Bob"))
local second = facts["agent.goal.request"]
assert(second.target_id == 8 and facts["agent.goal.cancel"].request_id == first.request_id)
assert(second.request_id ~= first.request_id and second.follow_distance == 80 and second.stop_distance == 40)
facts["agent.goal.status"] = {request_id=first.request_id, state="failed", reason="no_path"}
scene.players, scene.players_complete = {alice}, false
tick(); tick()
assert(not state.follow.query and state.active_request.target == "Bob")
scene.players_complete = true
tick(); tick()
local lookup = read("follow-find.active")
assert(lookup:match("^id=([%w_-]+)\ntarget=Bob\n$"))
assert(facts["agent.goal.cancel"].request_id == second.request_id)
write("follow-find.result", lookup .. "status=located\nfrom=100\ngoal=200\n")
tick()
assert(state.follow_report.phase == "planning")
write("agent-routes.result", read("agent-routes.request") .. "G\t200\nL\t100\t200\teast\t8,2\t\nend\n")
tick()
local crossing = facts["agent.goal.request"]
assert(crossing.kind == "navigate" and crossing.target_kind == "crossing" and crossing.target_map_id == 200)
world.map_id, world.scene_generation, scene.players = 200, 2, {bob}
tick()
assert(facts["agent.goal.request"] == crossing, "landing alone is not confirmation")
facts["agent.goal.status"] = {request_id=crossing.request_id, state="done"}
tick()
local landed = facts["agent.goal.request"]
assert(landed.kind == "follow" and landed.target_id == 8 and landed.scene_generation == 2)
assert(state.active_request.target == "Bob" and landed.request_id ~= second.request_id)
scene.players = {}
tick(); tick()
local stale = read("follow-find.active")
message("#停止")
assert(tick():find("停止请求已受理") and not state.follow and not io.open(root .. "/follow-find.active"))
write("follow-find.result", stale .. "status=timeout_or_offline\n")
message("#跟随 Bob")
tick(); tick(); tick()
assert(state.follow.query)
write("follow-find.result", read("follow-find.active") .. "status=different_channel\n")
assert(tick() == "Alice:已停止跟随 Bob：不在同一频道" and not state.active_request)
write("queue/slot1.cmd", "id=host_follow\nsource=host\nkind=follow\ntarget=Bob\nttl=0\n")
scene.players = {bob}
assert(tick() == "" and read("queue/done/host_follow") == "ok\n" and state.follow)
bob.character_id = 99
assert(tick() == "" and not state.active_request and state.follow_report.reason == "target_changed")

-- 同一个队聊入口，经真实的找人和行程邮箱选择旅程，只有消费、换图和外部观察由样本提供。
do
    local saved, config = state, read("config.conf")
    local settings = config .. "manage_pet=0\nmanage_equip=0\nmanage_restock=0\n"
    write("config.conf", settings)
    context.agent_maintenance = true
    actor.mesos, actor.mesos_checksum_valid = 800, true
    state, scene.players = manager.new(), {}
    local function locate(goal)
        write("follow-find.result", read("follow-find.active") .. ("status=located\nfrom=%d\ngoal=%d\n"):format(world.map_id, goal))
        return tick()
    end
    local function prepare(start)
        world.map_id, world.scene_generation = start, world.scene_generation + 1
        message("#跟随", "Alice", "party")
        assert(tick():find("跟随请求已受理"))
        tick(); locate(103000000)
        assert(state.follow_report.phase == "planning")
        return read("agent-routes.request") .. "G\t103000000\n"
    end
    local direct = "T\t103000000\t800\ttown\nend\n"
    local last = "L\t103010000\t103000000\ttop00\t1556,307\t-2279,153\n"
    local two = "L\t103020000\t103010000\twest00\t2412,575\t1530,1618\n" .. last
    local function choose(start, legs)
        write("agent-routes.result", prepare(start) .. legs .. direct)
        return tick()
    end
    choose(103010000, last)
    assert(state.follow.leg.portal == "top00" and not state.maintenance.handoff)
    write("config.conf", settings .. "manage_paid_travel=0\n")
    choose(103020000, two)
    assert(state.follow.leg.portal == "west00" and not state.maintenance.handoff)
    assert(choose(260000000, ""):find("没有可用的跨图路线"))
    write("config.conf", settings)
    actor.mesos = 799
    assert(choose(260000000, ""):find("没有可用的跨图路线") and not state.maintenance.handoff)
    actor.mesos = 800
    prepare(260000000)
    message("#停止"); tick()
    assert(not io.open(root .. "/agent-routes.request") and not state.follow)
    choose(103020000, two)
    assert(state.follow_report.phase == "confirming" and not state.maintenance.handoff)
    locate(101000000) -- 已换图，不可按上一目的地扣费。
    assert(state.follow_report.goal == 101000000 and not state.maintenance.handoff)
    choose(103020000, two); locate(103000000)
    assert(state.maintenance.handoff.operation.destination == 103000000)
    message("#停止"); tick()
    assert(not state.maintenance.handoff and not state.maintenance.job and state.follow_report.phase == "stopped")
    for _, complete in ipairs({true, false}) do
        choose(260000000, ""); locate(103000000)
        assert(state.maintenance.handoff)
        scene.players_complete, scene.players = complete, complete and {alice} or {}
        tick(); tick()
        assert(not state.maintenance.handoff and not state.maintenance.job)
        assert(state.follow_report.phase == (complete and "tracking" or "waiting_observation"))
        scene.players_complete, scene.players = true, {}
    end
    choose(260000000, ""); locate(103000000)
    message("#跟随 Bob"); scene.players = {bob}; tick()
    assert(state.active_request.target == "Bob" and not state.maintenance.handoff)
    scene.players = {}
    choose(260000000, ""); locate(103000000)
    local handoff = assert(state.maintenance.handoff)
    assert(handoff.operation.kind == "teleport" and handoff.operation.destination == 103000000)
    local old = handoff.resume.previous
    assert(old.target == "Alice" and old.sender == "Alice" and old.character_id == actor.id)
    world.map_id, world.scene_generation, scene.players = 103000000, world.scene_generation + 1, {alice}
    context.tick.script_id = ("b"):rep(32)
    context.agent_resume = {character_id=actor.id, operation=handoff.operation, resume=handoff.resume,
        result={ok=true, status="arrived", map_id=world.map_id, scene_generation=world.scene_generation}}
    state = manager.new()
    tick(); tick()
    assert(state.follow_report.request_id == old.request_id and state.follow.leg.target_id == alice.character_id)
    local arrived = false
    for line in read("events.jsonl"):gmatch("[^\n]+") do
        if line:find('"type":"agent/follow_travel"',1,true) then arrived = line:find('"status":"arrived"',1,true) end
    end
    assert(arrived, "传送回执已确认，落图见到目标不能误记为消费前重新定位")
    assert(not state.maintenance.handoff and not state.maintenance.job)
    message("#停止"); tick()
    context.agent_resume, scene.players = nil, {}
    choose(260000000, ""); locate(103000000)
    local paid = state.maintenance.handoff
    world.map_id, world.scene_generation = 103000000, world.scene_generation + 1
    context.agent_resume = {character_id=actor.id, operation=paid.operation, resume=paid.resume,
        result={ok=true, status="arrived", map_id=world.map_id, scene_generation=world.scene_generation}}
    state = manager.new()
    tick(); tick(); tick(); locate(101000000)
    write("agent-routes.result", read("agent-routes.request") .. "G\t101000000\nT\t101000000\t800\ttown\nend\n")
    assert(tick():find("没有可用的跨图路线") and not state.maintenance.handoff, "重逢前不再扣费")
    context.agent_resume, context.handoff_idle = nil, "teleport"
    context.stopped_follow = {sender="Alice",target="Bob"}
    state = manager.new()
    assert(tick() == "Alice:已停止跟随 Bob：传送交接未完成，请核对位置和金币")
    assert(tick() == "" and not state.active_request and not state.maintenance.job and not state.follow)
    context.stopped_follow, context.handoff_idle = nil, nil
    context.agent_resume, context.agent_maintenance = nil, nil
    state, world.map_id, world.scene_generation, scene.players = saved, 200, 2, {bob}
    actor.mesos, actor.mesos_checksum_valid = nil, nil
    write("config.conf", config)
end
context.tick.script_id = "main"

-- 复活只在实际确认后回复一次，不因未收到即时回执再派发。
actor.hp = 0
message("#复活")
assert(tick() == "" and tick() == "" and revives == 1)
actor.hp = 100
assert(tick() == "Alice:复活成功" and tick() == "" and revives == 1)

-- 正在自动补给时共用同一笔结果，并把聊天身份交给既有服务。
local maintenance = require("lib.agent.maintenance")
state.maintenance = maintenance.new(context)
local worker = state.maintenance
worker.job = {kind="supply", child=true, previous={kind="follow",target="Old"}}
worker.child = {request_id="supply-leg"}
message("#补给", "Bob", "party", 1800000000123)
assert(tick() == "Bob:补给请求已受理" and not worker.job.previous)
local supply = read("supply/slot1.request")
assert(supply:find("id=" .. worker.job.id .. "\nsender=Bob\n",1,true))
assert(supply:find("instance_id=test-instance\ncreated_ms=1800000000123\nrun_id=chat-test\n",1,true))
local first_supply = worker.job.id
message("#补给")
assert(tick():find("补给请求已受理") and worker.job.id ~= first_supply)
assert(read("supply/slot2.request"):find("id=" .. worker.job.id .. "\nsender=Alice\n", 1, true))

-- 启动时不需要目标职业；运行中的权限变化同时约束三种指令来源，不能重启主控。
local limited = "manage_ap=0\nmanage_sp=0\nmanage_advance=0\nmanage_rewards=0\nmanage_refuge=0\n"
    .. "manage_revive=0\nmanage_restock=0\nmanage_travel=0\nmanage_party=0\nmanage_metrics=0\n"
state = manager.new()
write("config.conf", limited .. "manage_chat=0\n")
message("#打猎")
message("#频道 1")
actor.ap, actor.sp = 5, 2
assert(tick() == "" and not state.active_request and facts["agent.goal.request"].kind == "maintenance")
assert(context.state.profession_report.status == "disabled" and context.state.rewards_report.status == "disabled")
local scheduler = state.sessions["agent:scheduler"].session_id
write("config.conf", limited .. "manage_chat=1\n")
assert(tick() == "" and not state.active_request)
message("#打猎")
assert(tick():find("请求已受理") and state.active_request.kind == "hunt" and not state.sampling)
local running = state.active_request
for line, why in pairs({["#补给"]="已关闭补货", ["#复活"]="已关闭复活", ["#跟随"]="已关闭组队",
    ["#频道 5"]="已关闭跨图"}) do
    message(line)
    assert(tick():find(why) and state.active_request == running and channel == 20)
end
write("config.conf", limited .. "manage_hunt=0\n")
write("queue/slot1.cmd", "id=blocked_cli\nsource=cli\nkind=hunt\nttl=0\n")
tick()
assert(not state.active_request and facts["agent.goal.cancel"].request_id == running.request_id)
assert(read("queue/rejected/blocked_cli") == "rejected=hunt_disabled\n")
write("queue/slot1.cmd", "id=blocked_web\nsource=web\nkind=move\nmove_kind=map\ntarget=123\nttl=0\n"
    .. "session_id=main\ncharacter_id=42\n")
tick()
assert(read("queue/rejected/blocked_web") == "rejected=travel_disabled\n")
write("config.conf", limited)
message("#打猎")
assert(tick():find("请求已受理"))
message("#停止")
message("#补给")
assert(tick():find("停止请求已受理") and not state.active_request)
write("config.conf", limited .. "manage_party=1\n")
message("#跟随 Bob")
assert(tick():find("跟随请求已受理") and state.follow.leg.kind == "follow")
scene.players = {}
tick()
assert(tick():find("已关闭跨图") and not state.follow and not io.open(root .. "/follow-find.active"))
message("#打猎")
assert(tick():find("请求已受理"))
actor.hp = 0
message("#复活")
assert(tick():find("已关闭复活") and not state.active_request and not state.return_hunt)
assert(tick() == "" and revives == 1 and state.sessions["agent:scheduler"].session_id == scheduler)
write("config.conf", limited:gsub("manage_revive=0", "manage_revive=1"))
tick(); tick()
assert(revives == 2 and not state.return_hunt)
actor.hp = 100
tick(); tick()
assert(not state.active_request and not state.condition.dead)
print("agent chat: ok")

-- 走真实主控入口与文件槽。Web 只写原消息 ID 和单行台词，不能指定目标或动作。
state = manager.new()
write("config.conf", limited)
os.time = function() return 1800000000 + context.tick.time end
context.chat.party = function(line, meta)
    last_meta = meta
    replies[#replies + 1] = "party:" .. line
    return true
end
actor.party = {status = "joined", id = 27, generation = 3, member_ids = {42, 8}, leader_id = 8}
local function lease(owner, seconds)
    write("director.conf", ("session_id=%s\nexpires_ms=%d\n"):format(owner or "main", (os.time() + (seconds or 60)) * 1000))
end
local function absent(name) assert(not io.open(root .. "/" .. name, "rb"), name) end
local function answer(index, id, line)
    write("director" .. index .. ".reply", "id=" .. id .. "\ntext=" .. line .. "\n")
end
local function request(index)
    local name = "director" .. index .. ".request"
    local data = read(name)
    assert(os.remove(root .. "/" .. name))
    return assert(data:match('"id":"([%w_]+)"')), data
end
local outbox = {}
context.chat.sent = function()
    local batch = outbox
    outbox = {}
    return batch
end
local function sent(channel, line, target, generation, meta)
    outbox[#outbox + 1] = {id = "sent_" .. #outbox + 1, created_ms = os.time() * 1000,
        channel = channel, text = line, target = target, party_generation = generation,
        source = meta and meta.source, reply_to = meta and meta.reply_to}
end
for _, owner in ipairs({"", "other", "main"}) do
    if owner ~= "" then lease(owner, owner == "main" and 0 or 60) end
    message("没有授权")
    sent("whisper", "没有授权", "Alice")
    assert(tick() == "" and #outbox == 0)
    absent("director1.request")
end
lease()
message("#帮助")
message("where")
message("废都准备报名，请队员确认等级。", "Bob", "party")
message("Bob，请把通行证交给我。", "Bob", "party")
message("通行证已落地，队长请捡第44号物品。", "Bob", "party")
message(" /命令")
message("不应转发", "Bot", "party")
message("收包时还在上一队", "Bob", "party")
inbox[#inbox].party_generation = 2
assert(tick():find("我在村庄"))
assert(last_meta.source == "command" and not last_meta.reply_to)
for i, line in ipairs({"#帮助", "where", "废都准备报名", "Bob，请把通行证交给我。", "通行证已落地", " /命令"}) do
    local id, data = request(i)
    assert(data:find('"kind":"context"') and data:find(line, 1, true) and not data:find('"target"'))
    if i >= 3 and i <= 5 then
        assert(data:find('"channel":"party"') and data:find('"source":"coordination"'))
    else
        assert(data:find('"source":"command"'))
    end
    answer(i, id, "越权回复")
end
absent("director7.request")
sent("whisper", "秘密回执", "Alice")
sent("party", "证书收齐了", nil, 3, {source = "coordination"})
sent("party", "旧队", nil, 2)
assert(tick() == "")
local receipt, outgoing = request(1)
local signal, broadcast = request(2)
assert(outgoing:find('"kind":"sent"') and outgoing:find('"sender":"Bot"') and outgoing:find('"target":"Alice"'))
assert(outgoing:find('"channel":"whisper"') and outgoing:find("秘密回执") and not outgoing:find('"party_'))
assert(broadcast:find('"kind":"sent"') and broadcast:find('"sender":"Bot"') and not broadcast:find('"target"'))
assert(broadcast:find('"party_generation":3') and broadcast:find("证书收齐了"))
assert(outgoing:find('"source":"script"') and broadcast:find('"source":"coordination"'))
absent("director3.request")
answer(1, receipt, "越权私聊")
answer(2, signal, "越权队聊")
message('秘密"内容')
message("证书收齐了，你还缺几张？", "Bob", "party")
assert(tick() == "")
local whisper, private = request(1)
local team, public = request(2)
assert(private:find('"kind":"heard"') and public:find('"kind":"heard"'))
assert(private:find('"source":"chat"') and public:find('"source":"chat"'))
absent("director3.request")
assert(private:find('"text":"秘密\\"内容"', 1, true) and not private:find('"party_'))
assert(private:find('"character_id":42') and private:find('"session_id":"main"') and private:find('"channel":"whisper"'))
assert(public:find('"party_id":27') and public:find('"party_generation":3') and public:find('"sender":"Bob"'))
local snapshot = read("state.json")
assert(snapshot:find('"chat_actor":{"channel":1,"enabled":true,"job":231,"level":72,"map_name":"村庄",'
    .. '"name":"Bot","party_role":"member"}', 1, true))
assert(not snapshot:find("秘密") and not read("events.jsonl"):find("秘密"))
answer(1, team, "错槽")
answer(2, team, "证书收齐了，谢谢！")
assert(tick() == "party:证书收齐了，谢谢！")
assert(last_meta.source == "director" and last_meta.reply_to == team)
answer(1, whisper, "你好")
answer(2, team, "重放")
assert(tick() == "Alice:你好" and tick() == "")
assert(last_meta.source == "director" and last_meta.reply_to == whisper)
sent("whisper", "你好", "Alice", nil, last_meta)
assert(tick() == "")
local _, confirmed = request(1)
assert(confirmed:find('"source":"director"') and confirmed:find('"reply_to":"' .. whisper .. '"'))

for _, line in ipairs({"#跟随", "  #别名", "　/指令", "!执行", "@指令", "a\n#停止", "a\rb", "a\0b", " ",
    "废都等级符合要求，我准备好了。", "这局废都我来自动带队，大家按题收券。", "优惠券收齐了，我继续帮忙。",
    "我退券时停了，还没换证。请检查弹窗和背包，别重复丢券。",
    "这局废都我来自动带队，大家按题收集证书。", "证书收齐了，我继续帮忙。",
    "我退还证书时停了，还没换到通行许可证。请检查弹窗和背包，别重复丢证书。",
    "我已到克鲁特身边，带了2张通行许可证。", "通行许可证已经由队长捡起。",
    "我交的1张通行许可证，队长已捡。", "队友，请把通行许可证交给我。", "通行许可证已落地，队长请捡第44号物品。",
    "我已恢复组队任务，请同步一下本关进度。", "我交的1张通行证，队长已捡。",
    "我已到克鲁特身边，带了2张通行证。", "通行证已经由队长捡起。", "废都第2次检查，左上绳、右上绳、右下绳不对，换一组。",
    "队友，请把通行证交给我。", string.rep("甲", 61), "\255"}) do
    lease() -- 每条独立验证。新旧协作句一起测时，模拟时间会超过最初的 60 秒。
    message("聊聊", "Bob", "party")
    assert(tick() == "")
    local id = request(1)
    answer(1, id, line)
    assert(tick() == "" and not state.active_request)
    absent("director1.reply")
end

for _, change in ipairs({"generation", "party", "actor", "session", "lease", "disabled", "expired"}) do
    lease()
    message("在吗", "Bob", "party")
    assert(tick() == "")
    local id = read("director1.request"):match('"id":"([%w_]+)"')
    answer(1, id, "迟到")
    if change == "generation" then actor.party.generation = 4
    elseif change == "party" then actor.party.id = 88
    elseif change == "actor" then actor.id, actor.party.member_ids[1] = 12, 12
    elseif change == "session" then context.tick.script_id = "new"; lease("new")
    elseif change == "lease" then lease("main", 0)
    elseif change == "disabled" then
        write("config.conf", limited .. "manage_chat=0\n")
        message("关停期间")
        sent("whisper", "关停期间", "Alice")
    else context.tick.time = context.tick.time + 20 end
    assert(tick() == "")
    absent("director1.request")
    absent("director1.reply")
    if change == "disabled" then assert(#outbox == 0 and read("state.json"):find('"chat_actor":{"enabled":false', 1, true)) end
    write("config.conf", limited)
    actor.id, actor.party.member_ids[1], actor.party.generation, actor.party.id, context.tick.script_id = 42, 42, 3, 27, "main"
end

lease()
message("仍需回复")
for i = 2, 7 do message("闲聊" .. i) end
sent("whisper", "已发", "Bob")
assert(tick() == "")
local waiting = request(1)
request(8)
message("填补历史槽")
assert(tick() == "" and read("director8.request"):find("填补历史槽"))
answer(1, waiting, "还在")
assert(tick() == "Alice:还在")
lease("other")
assert(tick() == "")

lease()
for i = 1, 9 do message("闲聊" .. i) end
assert(tick() == "")
absent("director9.request")
local old = request(2)
message("新消息", "Carol")
assert(tick() == "")
local current, data = request(2)
assert(data:find("新消息") and read("director1.request"):find("闲聊1"))
answer(2, old, "旧消息")
assert(tick() == "")
answer(2, current, string.rep("好", 60))
assert(tick() == "Carol:" .. string.rep("好", 60))
lease("other")
assert(tick() == "")
for i = 1, 8 do absent("director" .. i .. ".request") end

-- 无待答时不轮询文件；有待答时不逐帧检查磁盘。原生拒绝不可编码文本后也不能再次发送。
lease()
local open, reads = io.open, 0
io.open = function(path, mode)
    if path:find("/director", 1, true) and mode == "rb" then reads = reads + 1 end
    return open(path, mode)
end
tick(); tick()
assert(reads == 0)
message("好啊")
tick()
local id = request(1)
answer(1, id, "😀")
local attempts = 0
context.chat.whisper = function(name, line)
    assert(name == "Alice" and line == "😀")
    attempts = attempts + 1
    return false, "chat_encoding"
end
reads = 0
context.tick.time = context.tick.time + 0.1
require("lib.agent.chat").poll(context, state, {})
assert(reads == 0 and attempts == 0)
io.open = open
tick()
answer(1, id, "😀")
tick()
assert(attempts == 1)
print("chat bridge: ok")
