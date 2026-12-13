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
local actor = {id=42, level=72, job=231, hp=100, max_hp=100, mp=90, max_mp=100, skills={}, x=1, y=2}
local context = {
    state = {bot_root=root}, plugin_root="bot", plugin_package_root="bot",
    plugins = {start=function(id) return id end}, events = {publish=function() end},
    tick = {time=0, script_id="main", session_status=function() return {status="running",control_released=true} end},
    shared = {publish=function(k,v) facts[k] = v; return true end, read=function() end},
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
message("#跟随")
message("#come", "Bob", "party")
message("#位置")
message("#复活")
message("#补给")
local result = tick()
assert(result:find("Alice:新版暂不支持跟随") and result:find("Bob:新版暂不支持召唤"))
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
message("#任务 新手法师的第一次修炼")
assert(tick():find("已提交"))
local quest = read("quest/slot1.request")
assert(quest:find("selector=新手法师的第一次修炼\n") and quest:find("run_id=chat%-test\n"))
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
print("agent chat: ok")
