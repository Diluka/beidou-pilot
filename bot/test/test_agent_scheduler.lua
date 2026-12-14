package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- P1 调度会话离线用例：假 env 提供扁平事实/事件/时钟，验证目标拆任务、槽分配、
-- 等待超时、执行体缺位和取消；不启动真实会话。
local protocol = require("lib.agent.protocol")
local scheduler = require("lib.agent.scheduler")
local navigate_handler = require("lib.agent.navigate_handler")

local function copy(value)
    local result = {}
    for key, item in pairs(value or {}) do result[key] = item end
    return result
end

local function fake_env()
    local env = {now = 0, facts = {}, log = {}, queue = {}, seq = 0}
    function env.publish(topic, value)
        env.facts[topic] = {value = copy(value), session_id = value.session_id or "scheduler"}
        return true
    end
    function env.read(topic)
        return env.facts[topic]
    end
    function env.event(topic, value)
        env.log[#env.log + 1] = {topic = topic, value = copy(value)}
        return #env.log
    end
    function env.poll()
        if #env.queue == 0 then return {events = {}, next = env.seq} end
        local batch = env.queue
        env.queue = {}
        return {events = batch, next = batch[#batch].seq or env.seq}
    end
    function env.result(task_id, status, reason, executor)
        executor = executor or "movement"
        env.seq = env.seq + 1
        env.queue[#env.queue + 1] = {
            seq = env.seq,
            topic = protocol.result_topic(executor),
            value = {task_id = task_id, executor = executor, status = status, reason = reason or ""},
        }
    end
    function env.touch(task_id, executor)
        executor = executor or "movement"
        local value = {task_id = task_id, executor = executor, phase = "executing", session_id = executor,
            state = "running", sent_at = env.real_now or env.now}
        env.facts[protocol.ack_topic(executor)] = {value = value, session_id = executor}
        env.facts[protocol.state_topic(executor)] = {value = value, session_id = executor}
    end
    return env
end

local function new_scheduler(overrides)
    local config = {
        resource_wait_ms = 3000,
        executor_stale_ms = 3000,
    }
    for key, value in pairs(overrides or {}) do config[key] = value end
    return scheduler.new({handlers = {navigate = navigate_handler}, config = config})
end

local function goal_events(env, state)
    local list = {}
    for _, item in ipairs(env.log) do
        if item.topic == protocol.GOAL_RESULT_TOPIC and item.value.state == state then list[#list + 1] = item end
    end
    return list
end

-- 1) 目标拆成一个 movement 任务；结果 arrived 后目标完成、槽释放。
local env, state = fake_env(), new_scheduler()
local goal_id = assert(scheduler.submit_goal(state, {kind = "navigate", target = {
    kind = "point", x = 60, y = 100, tolerance = 12,
}}, env.now))
assert(scheduler.step(state, env))
local fact = env.facts[protocol.task_topic("movement")]
assert(fact and fact.value.task_id == "t1", "scheduler should publish movement task")
assert(fact.value.goal_kind == "point" and fact.value.x == 60 and fact.value.slots == "move",
    "task fact should carry flat goal fields and slots")
env.touch("t1")
env.result("t1", "arrived")
assert(scheduler.step(state, env))
assert(scheduler.goal_status(state, goal_id).state == "done", "arrived movement should finish goal")
assert(next(state.slots.owners) == nil, "goal completion should release slots")
assert(#goal_events(env, "done") == 1, "goal done event should be published exactly once")

-- 2) 两个目标抢同一个槽：第二个等待，第一个完成后激活。
env, state = fake_env(), new_scheduler()
local first = assert(scheduler.submit_goal(state, {kind = "navigate", target = {kind = "point", x = 1, y = 1}}, env.now))
local second = assert(scheduler.submit_goal(state, {kind = "navigate", target = {kind = "point", x = 2, y = 2}}, env.now))
assert(scheduler.step(state, env))
assert(env.facts[protocol.task_topic("movement")].value.task_id == "t1")
assert(scheduler.goal_status(state, second).state == "active")
env.touch("t1")
env.result("t1", "arrived")
assert(scheduler.step(state, env))
assert(scheduler.goal_status(state, first).state == "done")
assert(env.facts[protocol.task_topic("movement")].value.task_id == "t2", "second task should activate after slot release")
assert(state.slots.owners.move == "t2")
env.touch("t2")
env.result("t2", "arrived")
assert(scheduler.step(state, env))
assert(scheduler.goal_status(state, second).state == "done")

-- 3) 等槽超时：第二个目标拿不到槽，等满等待时间后资源不可用失败。
env, state = fake_env(), new_scheduler({resource_wait_ms = 500, executor_stale_ms = 60000})
first = assert(scheduler.submit_goal(state, {kind = "navigate", target = {kind = "point", x = 1, y = 1}}, env.now))
second = assert(scheduler.submit_goal(state, {kind = "navigate", target = {kind = "point", x = 2, y = 2}}, env.now))
assert(scheduler.step(state, env))
env.now = env.now + 0.6
assert(scheduler.step(state, env))
assert(scheduler.goal_status(state, first).state == "active")
assert(scheduler.goal_status(state, second).state == "failed", "waiting goal should fail on resource timeout")
assert(scheduler.goal_status(state, second).reason == "slot_busy:move",
    "resource failure should identify the busy slot")

-- 4) 执行体缺位：没有 ack/state 更新，超过 stale 后任务失败。
env, state = fake_env(), new_scheduler({executor_stale_ms = 1000})
goal_id = assert(scheduler.submit_goal(state, {kind = "navigate", target = {kind = "point", x = 1, y = 1}}, env.now))
assert(scheduler.step(state, env))
env.now = env.now + 2
assert(scheduler.step(state, env))
assert(scheduler.goal_status(state, goal_id).state == "failed")
assert(scheduler.goal_status(state, goal_id).reason == "executor_missing")

-- Hunt 报活使用真实发布时间，暂停前遗留的反馈、其他任务或其他场景不能续命。
do
    local worker = {executor = "movement", slots = {"move"}, params = {hunt = true, map_id = 7, scene_generation = 4}}
    local function trial()
        local e = fake_env()
        local s = scheduler.new({handlers = {hunt = {start = function() return {worker} end}}})
        local id = assert(scheduler.submit_goal(s, {kind = "hunt"}, 0))
        e.real_now = 100
        assert(scheduler.step(s, e))
        local task = e.facts[protocol.task_topic("movement")].value
        e.now, e.real_now = 1, 105 -- 已扣除 4 秒的暂停，不能直接拿执行体时钟续期。
        local ack = {executor = "movement", task_id = task.task_id, session_id = "owner", state = "running",
            map_id = 7, scene_generation = 4, sent_at = 104.5}
        e.facts[protocol.ack_topic("movement")] = {session_id = "owner", value = ack}
        return s, e, id, ack
    end
    local s, e, id = trial()
    assert(scheduler.step(s, e))
    e.now, e.real_now = 3.5, 107.5
    assert(scheduler.step(s, e) and scheduler.goal_status(s, id).state == "active")
    e.now, e.real_now = 3.501, 107.501
    assert(scheduler.step(s, e) and scheduler.goal_status(s, id).reason == "executor_missing")
    for key, bad in pairs({task_id="t2", executor="combat", map_id=9, scene_generation=5, session_id="other", state="stopped",
        sent_at=105.5}) do
        local state, env, goal, ack = trial()
        ack[key] = bad
        assert(scheduler.step(state, env))
        env.now, env.real_now = 3.01, 107.01
        assert(scheduler.step(state, env) and scheduler.goal_status(state, goal).reason == "executor_missing", key)
    end
end

do
    -- 即使站位、ACK 和结果事件都过期，也只能核销本任务的真实受理终态。
    local e, s = fake_env(), new_scheduler()
    local session = {status = "running"}
    e.workers, e.session_status = {movement = "new"}, function(id) assert(id == "new"); return session end
    local id = assert(scheduler.submit_goal(s, {kind = "navigate", request_id = "walk", controller = "main",
        request_kind = "navigate", target = {kind = "point", x = 1, y = 2}}, 0))
    assert(scheduler.step(s, e))
    local task = e.read(protocol.task_topic("movement")).value
    assert(task.request_id == "walk" and task.worker == "new" and task.controller == "main")
    e.result(task.task_id, "arrived")
    e.queue[1].source = "old"
    session.return_reason = e.queue[1].value
    e.now = 0.6
    assert(scheduler.step(s, e) and scheduler.goal_status(s, id).state == "active")
    for i = 1, 12 do
        local current = e.read(protocol.task_topic("movement")).value
        session.accepted_return_reason = {task_id = current.task_id, executor = "movement", state = "running",
            session_id = "new", sent_at = e.now, dispatch = current.dispatch}
        e.now = e.now + (i % 2 == 1 and 0.6 or 1.5)
        assert(scheduler.step(s, e) and scheduler.goal_status(s, id).state == "active")
    end
    session.accepted_return_reason = session.return_reason
    e.now = e.now + 106
    assert(scheduler.step(s, e) and scheduler.goal_status(s, id).state == "done")
    assert(e.read(protocol.control_topic("movement")).value.action == "cancel")
    assert(scheduler.step(s, e) and #goal_events(e, "done") == 1)
end

do
    local e, s = fake_env(), new_scheduler()
    local id = assert(scheduler.submit_goal(s, {kind = "navigate", target = {kind = "point", x = 1, y = 2}}, 0))
    local publish = e.publish
    e.publish = function(topic, value)
        if topic == protocol.task_topic("movement") then return false, "shared_full" end
        return publish(topic, value)
    end
    assert(scheduler.step(s, e) and scheduler.goal_status(s, id).reason == "shared_full")
    assert(e.read(protocol.control_topic("movement")).value.action == "cancel" and not next(s.slots.owners))
end

-- 5) 取消目标：发布 cancel 控制、释放槽、终态 cancelled。
env, state = fake_env(), new_scheduler()
goal_id = assert(scheduler.submit_goal(state, {kind = "navigate", target = {kind = "point", x = 1, y = 1}}, env.now))
assert(scheduler.step(state, env))
scheduler.cancel_goal(state, goal_id, env.now)
assert(scheduler.step(state, env))
assert(scheduler.goal_status(state, goal_id).state == "cancelled")
assert(state.slots.owners.move == nil, "cancel should release slot")
local cancel_fact = env.facts[protocol.control_topic("movement")]
assert(cancel_fact and cancel_fact.value.action == "cancel", "cancel should publish control fact")
assert(#goal_events(env, "cancelled") == 1, "goal cancelled event should be published")

-- 6) movement/combat 最小协同：avoid_damage 偏好并发 combat 任务，到达后收掉战斗任务。
env, state = fake_env(), new_scheduler()
goal_id = assert(scheduler.submit_goal(state, {kind = "navigate", target = {
    kind = "point", x = 60, y = 100, avoid_damage = true,
    region_left = 0, region_top = -60, region_right = 200, region_bottom = 120,
    combat_skill_id = 4001002, combat_proximity_range = 90,
}}, env.now))
assert(scheduler.step(state, env))
local move_task = env.facts[protocol.task_topic("movement")].value
local combat_task = env.facts[protocol.task_topic("combat")]
assert(combat_task and combat_task.value.mode == "area_continuous", "avoid_damage must publish combat task")
assert(combat_task.value.skill_id == 4001002 and combat_task.value.proximity_range == 90,
    "combat task should carry dev skill proxy parameters")
assert(move_task.task_id ~= combat_task.value.task_id, "movement and combat must be separate tasks")
assert(state.slots.owners.move == move_task.task_id and state.slots.owners.skill == combat_task.value.task_id,
    "movement and combat must hold disjoint slots")
env.touch(move_task.task_id)
env.touch(combat_task.value.task_id, "combat")
-- combat 的失败不结束导航目标
env.result(combat_task.value.task_id, "failed", "need_escape", "combat")
assert(scheduler.step(state, env))
assert(scheduler.goal_status(state, goal_id).state == "active", "combat failure must not end navigation")
-- 到达后收掉仍活动的战斗任务并释放 skill 槽
env.touch(move_task.task_id)
env.result(move_task.task_id, "arrived")
assert(scheduler.step(state, env))
assert(scheduler.goal_status(state, goal_id).state == "done", "arrival should finish navigation goal")
assert(state.slots.owners.skill == nil and state.slots.owners.move == nil,
    "arrival must release both movement and combat slots")

-- 7) 到达先于 combat 完成：发布 cancel 控制并移除战斗任务。
env, state = fake_env(), new_scheduler()
goal_id = assert(scheduler.submit_goal(state, {kind = "navigate", target = {
    kind = "point", x = 60, y = 100, avoid_damage = true,
    region_left = 0, region_top = -60, region_right = 200, region_bottom = 120,
}}, env.now))
assert(scheduler.step(state, env))
local movement_id = env.facts[protocol.task_topic("movement")].value.task_id
local combat_id = env.facts[protocol.task_topic("combat")].value.task_id
env.touch(movement_id)
env.result(movement_id, "arrived")
assert(scheduler.step(state, env))
assert(scheduler.goal_status(state, goal_id).state == "done")
local combat_cancel = env.facts[protocol.control_topic("combat")]
assert(combat_cancel and combat_cancel.value.task_id == combat_id and combat_cancel.value.action == "cancel",
    "arrival must cancel the still-active combat task")
assert(state.slots.owners.skill == nil, "cancelled combat task must release skill slot")

-- 8) 不带偏好时仍是单 movement 任务（回归）。
env, state = fake_env(), new_scheduler()
goal_id = assert(scheduler.submit_goal(state, {kind = "navigate", target = {kind = "point", x = 1, y = 1}}, env.now))
assert(scheduler.step(state, env))
assert(env.facts[protocol.task_topic("combat")] == nil, "plain navigation must not start combat")

-- 入口文件会被 CLI 包装进 do ... end 后再追加 main 检查；顶层 return 会让包装失败。
local entries = {}
for _, path in ipairs({"bot/agent_scheduler.lua", "bot/agent_movement.lua"}) do
    local file = assert(io.open(path, "r"))
    local source = file:read("*a")
    file:close()
    local wrapped = "do\n" .. source
        .. "\nif type(main) ~= 'function' then error('strategy_entry_missing') end\n"
        .. "return {main=main}\nend\n"
    local sandbox = setmetatable({require = function(name)
        if name == "lib.io" then return {event = function() end} end
        return require(name)
    end}, {__index = _G})
    local chunk, reason = load(wrapped, "@" .. path .. ":wrapper", "t", sandbox)
    assert(chunk, path .. " must load under the CLI wrapper: " .. tostring(reason))
    entries[path] = chunk().main
end

-- 正式入口联动：同图跟随只持有一个移动任务。撤下续订或取消都不能留下追人的移动槽。
for _, ending in ipairs({"expired", "idle", "maintenance", "cancel", "long_frames"}) do
    local e = fake_env()
    local fixture = dofile("bot/test/fixtures/synthetic.lua")
    local scene = {ready = true, map_id = fixture.map_id, scene_generation = 1, character_id = 5,
        terrain = {status = "available", navigation = fixture.navigation}}
    local actor = {id = 5, hp = 50, x = 10, y = 100, on_ground = true}
    local other = {character_id = 8, name = "小明", x = 95, y = 100}
    local held
    local game = {world = scene, character = actor, scene = {players = {other}, players_complete = true}, player = {
        move = function(direction) held = direction; return true end,
        stop = function(scope) assert(scope == "owned"); held = nil; return true end,
    }}
    local function context(id)
        return {tick = {script_id = id}, state = {}, game = game, scene = scene, shared = e,
            events = {publish = e.event, poll = e.poll}}
    end
    local s, m = context("scheduler"), context("movement")
    local receipt
    s.state.controller, m.state.controller = "scheduler", "scheduler"
    m.state.scheduler = "scheduler"
    s.tick.session_status = function(id)
        assert(id == "movement")
        return {status = "running", accepted_return_reason = receipt}
    end
    e.publish(protocol.WORKERS_TOPIC, {scheduler = "scheduler", movement = "movement"})
    local function tick(now)
        s.tick.time, m.tick.time = now, now
        assert(entries["bot/agent_scheduler.lua"](s))
        local ok, result = entries["bot/agent_movement.lua"](m)
        assert(ok)
        receipt = result
        return e.facts["agent.state.movement"].value
    end
    local request = {kind = "follow", request_id = "follow-1", target = other.name, target_id = other.character_id,
        map_id = scene.map_id, scene_generation = 1, follow_distance = 80, stop_distance = 40, version = 1}
    e.publish("agent.goal.request", request)
    local initial = tick(0)
    assert(initial.phase == "executing" and held == "right" and initial.request_id == request.request_id)
    assert(initial.map_id == scene.map_id and initial.scene_generation == 1 and initial.target_id == other.character_id)
    assert(not e.facts["agent.task.combat"] and s.state.agent.slots.owners.move == initial.task_id)
    actor.x = 55
    assert(tick(0.1).phase == "holding" and not held)
    for i = 1, 6 do
        e.publish("agent.goal.request", request)
        assert(tick(i).task_id == initial.task_id and e.facts["agent.goal.status"].value.state == "active")
    end
    actor.x = 10
    assert(tick(6.1).phase == "executing" and held == "right" and s.state.agent.next_task == 1)
    local finish = 6.2
    if ending == "long_frames" then
        for _, t in ipairs({10.1, 50.1, 156.1}) do
            assert(tick(t).reason == "executor_recheck" and not held and receipt.state == "running")
        end
        assert(tick(156.2).phase == "executing" and held == "right" and s.state.agent.next_task == 1)
        finish = 156.3
        e.publish("agent.goal.request", {kind = "idle", epoch = "stop"})
    elseif ending == "expired" then
        e.facts["agent.goal.request"] = nil
        assert(tick(6.15).phase == "waiting_task" and not held)
        e.publish("agent.goal.request", request)
        assert(tick(6.18).phase == "executing" and held == "right" and s.state.agent.next_task == 1)
        e.publish("agent.goal.request", {kind = "idle", epoch = "stop"})
    elseif ending == "cancel" then
        e.publish("agent.goal.cancel", {request_id = request.request_id})
    else
        e.publish("agent.goal.request", {kind = ending, epoch = "stop"})
    end
    assert(tick(finish).phase == "stopped" and not held, ending)
    assert(not s.state.agent.slots.owners.move and e.facts["agent.goal.status"].value.state == "cancelled", ending)
end

print("agent scheduler tests passed")
