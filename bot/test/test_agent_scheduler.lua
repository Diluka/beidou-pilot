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
        env.facts[topic] = {value = copy(value), session_id = "scheduler"}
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
    function env.result(task_id, status, reason)
        env.seq = env.seq + 1
        env.queue[#env.queue + 1] = {
            seq = env.seq,
            topic = protocol.result_topic("movement"),
            value = {task_id = task_id, executor = "movement", status = status, reason = reason or ""},
        }
    end
    function env.touch(task_id)
        local value = {task_id = task_id, executor = "movement", phase = "executing"}
        env.facts[protocol.ack_topic("movement")] = {value = value, session_id = "movement"}
        env.facts[protocol.state_topic("movement")] = {value = value, session_id = "movement"}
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

-- 入口文件会被 CLI 包装进 do ... end 后再追加 main 检查；顶层 return 会让包装失败。
for _, path in ipairs({"bot/agent_scheduler.lua", "bot/agent_movement.lua"}) do
    local file = assert(io.open(path, "r"))
    local source = file:read("*a")
    file:close()
    local wrapped = "do\n" .. source
        .. "\nif type(main) ~= 'function' then error('strategy_entry_missing') end\n"
        .. "return {main=main}\nend\n"
    local chunk, reason = load(wrapped, "@" .. path .. ":wrapper")
    assert(chunk, path .. " must load under the CLI wrapper: " .. tostring(reason))
end

print("agent scheduler tests passed")
