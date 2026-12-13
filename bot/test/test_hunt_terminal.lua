-- 正式主控先于调度器运行；用和 Runtime 相同的过期边界模拟两个连续长帧。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local manager = require("lib.agent.manager")
local root = "tmp/bot-test-build/hunt-terminal"
assert(os.execute("mkdir -p " .. root))
local config = assert(io.open(root .. "/config.conf", "w"))
config:write("target_job=232\nresident_rewards_enabled=0\nresident_condition_enabled=0\nidle_refuge_delay=0\n")
config:close()

local data = dofile("bot/test/fixtures/synthetic.lua")
data.status, data.monster_spawns = "available", {}
local scene = {map_id = data.map_id, scene_generation = 1, character_id = 7, ready = true, terrain = data}
local actor = {id = 7, x = 20, y = 100, job = 200, level = 20, hp = 100, max_hp = 100, ap = 0, sp = 0,
    mp = 150, on_ground = true, magic_origin_is_caster = true, skills_complete = true,
    skills = {["2001005"] = {level = 20, resource = {mpCon = 20, mad = 40, attackCount = 2}}}}
local game = {world = scene, character = actor, scene = {monsters_complete = true, monsters = {}}}
local facts, sessions, commands, now = {}, {}, {}, 0
require("lib.io").poll = function() local batch = commands; commands = {}; return batch end
require("lib.receipts").offer = function(_, command) assert(command._ok, command._reason) end
local function context(id)
    return {
        state = {bot_root = root}, scene = scene, game = game,
        tick = {script_id = id, scene_generation = 1, session_status = function(key) return sessions[key] end},
        events = {poll = function() return {} end, publish = function() return true end},
        shared = {
            read = function(topic)
                local fact = facts[topic]
                if fact and now < fact.expires then return fact end
            end,
            publish = function(topic, value, ttl)
                facts[topic] = {value = value, session_id = id, expires = now + ttl / 1000}
                return true
            end,
        },
    }
end
local state, main = manager.new(), context(string.rep("a", 32))
main.plugin_root = "bot"
main.bot_deadline_ms = (os.time() + 3600) * 1000
sessions[main.tick.script_id] = {status = "running"}
main.plugins = {start = function(id, source)
    sessions[id] = {status = "running", control_released = true}
    local sandbox = setmetatable({}, {__index = _G})
    sessions[id].entry = assert(load(source, "@" .. id, "t", sandbox))()
    return id
end}
local function step(t, command)
    now, main.tick.time = t, t
    if command then commands = {{id = command, kind = command == "stop" and "stop" or "hunt", _ok = true}} end
    assert(manager.step(main, state))
    return facts["agent.goal.request"].value
end
local function targets()
    local file = assert(io.open(root .. "/targets.json"))
    local text = file:read("a")
    file:close()
    return text
end
assert(step(1, "first").request_id == "first")
local id = state.sessions["agent:scheduler"].session_id
local scheduler, session = context(id), sessions[id]
local function schedule()
    scheduler.tick.time = now
    local ok, reason = session.entry.main(scheduler)
    assert(ok == true)
    session.accepted_return_reason = reason
    return reason
end
assert(not schedule())
for i = 1, 25 do
    step(1 + i * 0.125)
    schedule()
end
local result = session.accepted_return_reason
assert(result.state == "failed" and result.reason == "executor_missing" and result.request_id == "first")
assert(result.goal_id == id .. ":g1" and state.hunt.version > 0)
-- 暂停期间也不能丢掉上一拍的已受理结果，主控不靠延长 TTL 或重发来询问终态。
game.dialog = {dialog_open = true, npc_id = 9900001}
now = now + 105.75
assert(not main.shared.read("agent.goal.status") and schedule() == result)
game.dialog = nil
assert(step(now + 163.6).kind == "idle" and not state.active_request)
assert(targets():find('"phase":"stopped"') and targets():find('"reason":"executor_missing"'))
schedule()
assert(scheduler.state.agent.next_goal == 1)

-- 旧请求终态、其它调度器的事实与未提交的返回值均不能结束新狩猎。
assert(step(now + 1, "next").request_id == "next")
session.return_reason = {request_id = "next", state = "failed", reason = "executor_missing"}
facts["agent.goal.status"] = {session_id = "stale", value = session.return_reason, expires = now + 3}
assert(step(now + 0.1).request_id == "next" and state.hunt.phase == "starting")
assert(not schedule())
for _ = 1, 10 do
    step(now + 0.125)
    schedule()
end
assert(state.hunt.version > 0)
assert(step(now + 105.75).request_id == "next")
assert(targets():find('"phase":"paused"') and targets():find('"reason":"progress_stale"'))
assert(step(now + 0.1, "stop").kind == "idle")
assert(state.hunt.phase == "stopped" and targets():find('"reason":"cancelled"'))
assert(step(now + 163.6).kind == "idle" and targets():find('"reason":"cancelled"'))
-- 尚未见过首份有效指令时仍显示准备；维护接管须撤下旧 Goal。
assert(step(now + 0.1, "late").request_id == "late" and state.hunt.phase == "starting")
assert(not schedule())
assert(step(now + 105.75).request_id == "late" and state.hunt.phase == "starting")
main.shared.publish("agent.goal.request", {kind = "maintenance"}, 3000)
local cancelled = schedule()
assert(cancelled.request_id == "late" and cancelled.state == "cancelled")
assert(step(now + 163.6).kind == "idle" and state.hunt.phase == "stopped")
assert(scheduler.state.agent.next_goal == 3)
sessions[main.tick.script_id].status = "cancelled"
local done, why = session.entry.main(scheduler)
assert(done == "done" and why == "manager_ended")
assert(os.remove(root .. "/config.conf"))
print("hunt terminal and long-frame progress tests passed")
