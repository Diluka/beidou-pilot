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
ok, status = plugin.main(worker)
assert(ok == true and status.phase == "question")
chat = {{channel = "party", sender = "队长", text = "#停止", created_ms = 2345, id = "stop1"}}
tick(); tick()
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
sessions[id].status, sessions[id].return_reason = "completed", "home"
tick()
assert(not state.kpq and state.active_request.target == "队友")
-- 城内真人队长不接受代报名；纯 Bot 队长明确请求且在拉克里斯身边时才接受。
local function signup()
    commands = {{kind = "kpq", id = "signup", _ok = true}}
    tick()
    return replies.signup._ok
end
assert(not signup())
c.party.leader_id = c.id
scene.npcs = {{template_id = 9020000, x = 540, y = 110}}
tick()
assert(not state.kpq and signup())
tick()
assert(state.kpq.binding.signup and state.kpq.binding.leader == c.id)
blocked = "party"
tick()
assert(not state.kpq and ctx.state.kpq.reason == "party_disabled")
print("KPQ manager: admission, interruption, party change, resume and explicit signup passed")
