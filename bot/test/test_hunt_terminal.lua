-- 正式主控先于调度器运行；用和 Runtime 相同的过期边界模拟两个连续长帧。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local manager = require("lib.agent.manager")
local root = "tmp/bot-test-build/hunt-terminal"
assert(os.execute("mkdir -p " .. root))
-- 默认只授权狩猎。关掉避险时，待命请求不让调度器启动移动。
local function configure(hunt, travel)
    local config = assert(io.open(root .. "/config.conf", "w"))
    config:write("manage_hunt=", hunt, "\n")
    for key in ("potions buffs buff_items refuge restock sell_items sell_equipment buy_equipment equip ap sp advance revive "
        .. "return_trip pet pet_buy cash rewards travel paid_travel scroll party coordination chat quest metrics map_heat")
        :gmatch("%S+") do
        config:write("manage_", key, "=", key == "travel" and travel or 0, "\n")
    end
    config:close()
end
configure(1)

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
assert(schedule().state == "active")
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
assert(step(now + 163.6).kind == "maintenance" and not state.active_request)
assert(targets():find('"phase":"stopped"') and targets():find('"reason":"executor_missing"'))
schedule()
assert(scheduler.state.agent.next_goal == 1)

-- 旧请求终态、其它调度器的事实与未提交的返回值均不能结束新狩猎。
assert(step(now + 1, "next").request_id == "next")
session.return_reason = {request_id = "next", state = "failed", reason = "executor_missing"}
facts["agent.goal.status"] = {session_id = "stale", value = session.return_reason, expires = now + 3}
assert(step(now + 0.1).request_id == "next" and state.hunt.phase == "starting")
assert(schedule().state == "active")
for _ = 1, 10 do
    step(now + 0.125)
    schedule()
end
assert(state.hunt.version > 0)
assert(step(now + 105.75).request_id == "next")
assert(targets():find('"phase":"paused"') and targets():find('"reason":"progress_stale"'))
assert(step(now + 0.1, "stop").kind == "maintenance")
assert(state.hunt.phase == "stopped" and targets():find('"reason":"cancelled"'))
assert(step(now + 163.6).kind == "maintenance" and targets():find('"reason":"cancelled"'))
-- 尚未见过首份有效指令时仍显示准备；维护接管须撤下旧 Goal。
assert(step(now + 0.1, "late").request_id == "late" and state.hunt.phase == "starting")
local progress = schedule()
assert(progress.state == "active" and progress.hunt_version and not progress.x)
assert(step(now + 1.5).request_id == "late" and state.hunt.phase == "observing")
assert(state.hunt.reason == "slow_updates" and not state.hunt.x and state.hunt.target_id == 0)
assert(step(now + 105.75).request_id == "late" and state.hunt.reason == "progress_stale")
main.shared.publish("agent.goal.request", {kind = "maintenance"}, 3000)
local cancelled = schedule()
assert(cancelled.request_id == "late" and cancelled.state == "cancelled")
assert(step(now + 163.6).kind == "maintenance" and state.hunt.phase == "stopped")
assert(scheduler.state.agent.next_goal == 3)
-- 用真实插件包装和会话归属验证 10Hz 决策、30Hz 动作错相。两执行器先于下一次调度
-- 获得回调时，主控的停止/换单已经生效；没有新授权时旧任务不能多走或多打一拍。
local actors, held, casts = {}, {}, 0
game.world.facing = "Right"
game.scene.monsters = {{object_id = 8, template_id = 100100, x = 89, y = 100, active = true,
    attack_rect = {left = 78, right = 100, top = 70, bottom = 100}}}
game.player = {
    skill = function(skill) if skill then casts = casts + 1 end; held.skill = skill; return true end,
    move = function(dir) held.direction = dir; return true end,
    jump = function() return true end,
    stop = function() held.direction = nil end,
}
for _, role in ipairs({"movement", "combat"}) do
    actors[role] = context(state.sessions["agent:" .. role].session_id)
end
local function execute()
    for _, role in ipairs({"movement", "combat"}) do
        local ctx = actors[role]
        ctx.tick.time = now
        local worker = sessions[ctx.tick.script_id]
        local ok, receipt = worker.entry.main(ctx)
        assert(ok == true)
        worker.accepted_return_reason = receipt
    end
end
step(now + 0.1, "managed")
for _ = 1, 8 do step(now + 0.1); schedule(); execute() end
assert(held.skill == 2001005 and casts > 0 and targets():find('"auto_skill_id":2001005'))
local before = casts
for i = 1, 6 do
    step(now + 1.5)
    local report = schedule()
    execute()
    assert(report.state == "active" and report.request_id == "managed")
    if i == 1 then assert(not held.skill and not held.direction and before == casts) end
end
assert(casts > before and scheduler.state.agent.next_goal == 4)
before = casts
step(now + 0.03, "replacement")
execute()
assert(not held.skill and not held.direction and casts == before)
schedule(); execute()
assert(held.skill and casts > before)
before = casts
step(now + 0.03, "stop"); execute()
assert(not held.skill and not held.direction and casts == before)
assert(schedule().state == "cancelled")
assert(state.hunt.reason == "cancelled" and scheduler.state.agent.next_goal == 5)

-- Runtime 只追加插件。调度重启的第一轮是旧执行器在前，不能等到每轮派发都过期才发现。
step(now + 0.1, "restart"); schedule(); execute()
local old_id = id
session.status = "completed"
step(now + 1.5)
id = state.sessions["agent:scheduler"].session_id
assert(id ~= old_id)
session, scheduler = sessions[id], context(id)
for _, ctx in pairs(actors) do
    local old = sessions[ctx.tick.script_id]
    local done, why = old.entry.main(ctx)
    assert(done == "done" and why == "scheduler_changed")
    old.status = "completed"
end
step(now + 1.5); schedule()
for role, ctx in pairs(actors) do
    local fresh = state.sessions["agent:" .. role].session_id
    assert(fresh and fresh ~= ctx.tick.script_id)
    actors[role] = context(fresh)
end
before = casts
for _ = 1, 6 do step(now + 1.5); schedule(); execute() end
assert(casts > before and state.active_request.request_id == "restart" and scheduler.state.agent.next_goal == 1)
-- 禁用用药与补货后，耗尽 MP 要把真实原因交还主控，不能等补给或自然回蓝后重启。
main.agent_maintenance = true
actor.mp = 0
step(now + 0.1)
local stopped = schedule()
execute()
assert(stopped.state == "failed" and stopped.reason == "mp_insufficient")
assert(not held.skill and not held.direction and not state.maintenance.job)
assert(step(now + 1.1).kind == "maintenance" and state.hunt.phase == "stopped")
assert(state.hunt.reason == "mp_insufficient" and targets():find('"hunt_unavailable":"mp_insufficient"'))
actor.mp = 150
assert(step(now + 1.1).kind == "maintenance" and not state.active_request and not state.maintenance.job)

-- 换成弩手，按当拍装备和技能选弩箭；剩余弓箭不能替代弩箭，也不能触发购物。
actor.job, actor.attack_profile = 320, {family = "crossBow", weapon_id = 1462003, action_set = 4, move_action = 8}
actor.skills = {[3000002] = {level = 8}, [3001005] = {level = 4, resource = {mpCon = 10, damage = 98, bulletCount = 2}}}
game.inventory = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1462003}},
    items = {{item_id = 2061000, quantity = 2}, {item_id = 2060000, quantity = 100}}}
game.scene.monsters[1].x = 45
game.scene.monsters[1].attack_rect = {left = 29, right = 61, top = 70, bottom = 100}
step(now + 0.1, "arrows"); schedule(); execute()
assert(held.skill == 3001005)
game.inventory.items[1].quantity = 1
step(now + 0.1); stopped = schedule(); execute()
assert(stopped.state == "failed" and stopped.reason == "projectile_ammo_unverified" and not held.skill)
assert(step(now + 1.1).kind == "maintenance" and not state.maintenance.job)
assert(targets():find('"hunt_unavailable":"projectile_ammo_unverified"'))
game.inventory.items[1].quantity = 2

-- 本次调度后、下次主控前关闭狩猎，执行器也必须撤销攻击，不等待下一份任务。
step(now + 0.1, "switch"); schedule(); execute()
assert(held.skill == 3001005)
before = casts
configure(0)
now = now + 0.03
execute()
assert(not held.skill and casts == before)
assert(step(now + 0.1).kind == "maintenance" and state.hunt.reason == "hunt_disabled")
schedule(); execute()
assert(not held.direction and not held.skill)
sessions[main.tick.script_id].status = "cancelled"
local done, why = session.entry.main(scheduler)
assert(done == "done" and why == "manager_ended")

-- 主控在新会话首次确认运行前就看到退出。前七次保留请求，第八次熔断必须撤销授权。
configure(1, 1)
local replies
require("lib.receipts").offer = function(_, command) replies[command.id] = command end
local function reset_manager()
    state, sessions, facts, replies = manager.new(), {[main.tick.script_id] = {status = "running"}}, {}, {}
end
local function check_disabled(broken)
    local attempts = broken.sequence
    commands = {{id = "stop", kind = "stop", _ok = true}, {id = "blocked", kind = "hunt", _ok = true}}
    assert(step(now + 1).kind == "maintenance" and replies.stop._ok)
    assert(not replies.blocked._ok and replies.blocked._reason == "executor_missing")
    assert(step(now + 60, "retry").kind == "maintenance" and not state.active_request)
    assert(not replies.retry._ok and replies.retry._reason == "executor_missing" and broken.sequence == attempts)
end
for _, role in ipairs({"scheduler", "movement", "combat", "maintenance"}) do
    reset_manager()
    local request = step(now + 1, role)
    assert(request.request_id == role and replies[role]._ok)
    local broken = state.sessions["agent:" .. (role == "maintenance" and "scheduler" or role)]
    for _ = 1, 7 do
        sessions[broken.session_id].status = "cancelled"
        assert(step(now + 0.55).request_id == role and not broken.disabled_at)
    end
    if role == "maintenance" then
        -- 说明页接管时暂存原请求；关窗成功也不能让已熔断的调度器续启狩猎。
        game.dialog = {dialog_open = true, npc_id = 9000066, dialog_type = 0, script_dialog_open = false,
            registered_talk_count = 1, focused_talk_dialog_open = true, choices = {}, lines = {"notice"}}
    end
    sessions[broken.session_id].status = "cancelled"
    local current = step(now + 0.55)
    assert(broken.disabled_at and not broken.session_id and broken.sequence == 8)
    assert(current.kind == "maintenance" and not state.active_request and state.hunt.phase == "stopped", role)
    if role == "maintenance" then
        assert(state.maintenance.job.kind == "notice")
        game.dialog = nil
        assert(step(now + 1).kind == "maintenance" and not state.maintenance.job and not state.active_request)
        assert(state.maintenance.report.notice == "dismissed" and state.hunt.phase == "stopped")
    else
        assert(state.hunt.reason == "executor_missing" and targets():find('"reason":"executor_missing"'))
    end
    check_disabled(broken)
    for _, entry in pairs(state.sessions) do
        if entry ~= broken then assert(entry.session_id and entry.sequence == 1) end
    end
end

-- 同步失败也按尝试次数熔断；退避期间每拍观察不算一次新故障。
local start = main.plugins.start
for _, failure in ipairs({"invalid_source", "source_unavailable", "exception"}) do
    reset_manager()
    main.plugin_root = failure == "source_unavailable" and root or "bot"
    main.plugins.start = function()
        if failure == "exception" then error("start failed") end
        return nil, "invalid_source"
    end
    assert(step(now + 1, failure).request_id == failure)
    local broken = state.sessions["agent:scheduler"]
    for _ = 1, 6 do
        assert(step(now + 1).request_id == failure)
        assert(step(now + 0.5).request_id == failure)
    end
    assert(not broken.disabled_at and step(now + 1).request_id == failure)
    assert(step(now + 0.5).kind == "maintenance" and broken.disabled_at, failure)
    assert(broken.sequence == (failure == "source_unavailable" and 0 or 8))
    assert(state.hunt.phase == "stopped" and state.hunt.reason == "executor_missing")
    check_disabled(broken)
end

-- 未决的启动不重复派发、不清掉先前失败；只有确认运行才重置连续故障。
reset_manager()
main.plugins.start, main.plugin_root = start, root
step(now + 1, "pending")
main.plugin_root = "bot"
step(now + 1.5)
local pending = state.sessions["agent:scheduler"]
sessions[pending.session_id].status = "cancelled"
step(now + 0.55)
local waiting = sessions[pending.session_id]
waiting.status = "starting"
assert(step(now + 60).request_id == "pending" and pending.sequence == 2 and pending.faults == 2)
waiting.status = "running"
assert(step(now + 1).request_id == "pending" and pending.faults == 0)
assert(os.remove(root .. "/config.conf"))
print("hunt terminal and long-frame progress tests passed")
