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
        whisper = function(name, line) replies[#replies+1] = name .. ":" .. line; return true end,
        info = function() return {channel=1, map_name="村庄"} end,
        change_channel = function(n) channel=n; return true end,
    },
}
local state = manager.new()
local function message(line, sender, kind, ms)
    local created = ms or 1800000000000 + context.tick.time * 1000
    inbox[#inbox+1] = {id=("chat_%d_%d"):format(created,#inbox+1), text=line, bytes=#line, sender=sender or "Alice",
        channel=kind or "whisper", created_ms=created}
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
assert(tick():find("Bob:停止未完成：已被更新的指令替换"))
assert(state.active_request.request_id == "new" and read("queue/done/new") == "ok\n")
message("#hunt")
message("#停下")
assert(tick():find("已被更新") and not state.active_request and facts["agent.goal.request"].kind == "idle")

-- 同一个意图：私聊默认发令者，队聊可指向第三人，回信仍只给发令者。
local scene, world = context.game.scene, context.game.world
local alice = {name="Alice", character_id=7, x=110, y=2}
local bob = {name="Bob", character_id=8, x=210, y=2}
scene.players, scene.players_complete = {alice, bob}, true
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
local id = assert(lookup:match("^id=([%w_-]+)\ntarget=Bob\n$"))
assert(facts["agent.goal.cancel"].request_id == second.request_id)
write("route.follow.json", ('{"request_id":"%s","from":100,"goal":200,"legs":[{"map":100,"portal":"east","x":8,"y":2}]}'):format(id))
write("follow-find.result", lookup .. "status=route_ready\nfrom=100\ngoal=200\n")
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
worker.job = {kind="supply", child=true}
worker.child = {request_id="supply-leg"}
message("#补给", "Bob", "party", 1800000000123)
assert(tick() == "Bob:补给请求已受理")
local supply = read("supply/slot1.request")
assert(supply:find("id=" .. worker.job.id .. "\nsender=Bob\n",1,true))
assert(supply:find("instance_id=test-instance\ncreated_ms=1800000000123\nrun_id=chat-test\n",1,true))
message("#补给")
assert(tick():find("其他补给请求") and not io.open(root.."/supply/slot2.request"))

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
