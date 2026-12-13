package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- movement 执行体 M1/M2 离线用例：fake world / fake player / fake 共享事实与事件，
-- 只验证执行体自己的状态机（观察门禁、同平台走、到达、取消、无进展、目标不可达）。
local protocol = require("lib.agent.protocol")
local executor = require("lib.movement.executor")
local synthetic = dofile("bot/test/fixtures/synthetic.lua")

local TASK_TOPIC = protocol.task_topic("movement")
local CONTROL_TOPIC = protocol.control_topic("movement")

local function copy(value)
    local result = {}
    for key, item in pairs(value or {}) do result[key] = item end
    return result
end

local function fake_env()
    local env = {
        now = 0,
        script_id = "movement-session",
        facts = {},
        events = {},
        calls = {},
        world = {
            ready = true,
            map_id = synthetic.map_id,
            scene_generation = 1,
            character = {id = 1, x = 10, y = 100, hp = 100, on_ground = true},
        },
    }
    function env.read(topic)
        local value = env.facts[topic]
        if value == nil then return nil end
        return {value = copy(value), session_id = env.script_id}
    end
    function env.publish(topic, value)
        env.facts[topic] = copy(value)
        return true
    end
    function env.event(topic, value)
        env.events[#env.events + 1] = {topic = topic, value = copy(value)}
        return #env.events
    end
    env.player = {
        move = function(direction, axis)
            env.calls[#env.calls + 1] = {direction = direction, axis = axis}
            return true
        end,
        stop = function(scope)
            env.calls[#env.calls + 1] = {stop = scope}
            return true
        end,
    }
    env.observe = function() return env.world end
    env.scene = function()
        return {terrain = {status = "available", navigation = synthetic.navigation, instance_id = "instance"}}
    end
    return env
end

local function set_task(env, overrides)
    local value = {
        task_id = "t1",
        executor = "movement",
        slots = "move",
        version = protocol.VERSION,
        goal_kind = "point",
        x = 60,
        y = 100,
        tolerance = 12,
        stay_after_arrival = false,
    }
    for key, item in pairs(overrides or {}) do value[key] = item end
    env.facts[TASK_TOPIC] = value
end

local function state_results(env)
    local results = {}
    for _, item in ipairs(env.events) do
        if item.topic == protocol.result_topic("movement") then results[#results + 1] = item.value end
    end
    return results
end

local function step(env, state)
    env.now = env.now + 0.03
    executor.step(state, env)
end

-- 1) 同平台走到目标点：方向正确、到达后放键、发布 arrived。
local env, state = fake_env(), {avoid = {}}
set_task(env)
for _ = 1, 300 do
    step(env, state)
    local direction
    for index = #env.calls, 1, -1 do
        if env.calls[index].stop then break end
        if env.calls[index].direction ~= nil then
            direction = env.calls[index].direction
            break
        end
    end
    if direction == "right" then
        env.world.character.x = env.world.character.x + 3
    elseif direction == "left" then
        env.world.character.x = env.world.character.x - 3
    end
    if #state_results(env) > 0 then break end
end
local result = state_results(env)[1]
assert(result and result.status == "arrived", "same-platform walk should arrive")
assert(math.abs(env.world.character.x - 60) <= 12, "walk should stop within tolerance")
local released = false
for _, call in ipairs(env.calls) do
    if call.stop == "owned" or (call.direction == nil and call.axis == "x") then released = true end
end
assert(released, "movement must release its input on arrival")
assert(state.task_id == nil, "task state should be cleared after terminal result")
local result_count = #state_results(env)
for _ = 1, 10 do step(env, state) end
assert(#state_results(env) == result_count, "terminal task must not be replayed from a stale task fact")

-- 2) 世界观察不可用：不发输入、只等待，不产生终态。
env, state = fake_env(), {avoid = {}}
env.world.ready = false
set_task(env)
for _ = 1, 10 do step(env, state) end
assert(#state_results(env) == 0, "waiting observation must not finish the task")
assert(env.facts[protocol.state_topic("movement")].phase == "waiting_observation",
    "movement should publish waiting state")
local wrote_direction = false
for _, call in ipairs(env.calls) do
    if call.direction ~= nil then wrote_direction = true end
end
assert(not wrote_direction, "must not write direction while observation is unavailable")

-- 3) 目标平台不可达：直接 blocked。
env, state = fake_env(), {avoid = {}}
set_task(env, {x = 5000, y = 5000})
for _ = 1, 5 do step(env, state) end
result = state_results(env)[1]
assert(result and result.status == "blocked", "unknown target platform should be blocked")
assert(result.reason == "target_platform_unknown", "blocked reason should identify target platform")

-- 4) 取消控制：放键并返回 cancelled。
env, state = fake_env(), {avoid = {}}
set_task(env)
step(env, state)
env.facts[CONTROL_TOPIC] = {task_id = "t1", executor = "movement", action = "cancel", version = protocol.VERSION}
step(env, state)
result = state_results(env)[1]
assert(result and result.status == "cancelled", "cancel control should terminate task")
released = false
for _, call in ipairs(env.calls) do
    if call.stop == "owned" or (call.direction == nil and call.axis == "x") then released = true end
end
assert(released, "cancel must release input")

-- 5) 角色不动：无进展重规划到上限后 blocked，不无限循环。
env, state = fake_env(), {avoid = {}}
set_task(env)
for _ = 1, 400 do
    step(env, state)
    if #state_results(env) > 0 then break end
end
result = state_results(env)[1]
assert(result and result.status == "blocked", "no progress should eventually block")
assert(result.reason == "no_progress", "blocked reason should be no_progress")

-- 6) 选中的怪仍在同一目标平台移动时，不重新启动已经在执行的跨平台边。
env, state = fake_env(), {avoid = {}}
env.world.character.x, env.world.character.y = 130, 80
local position = protocol.state_topic("combat")
set_task(env, {goal_id = "combat", position_topic = position})
env.facts[TASK_TOPIC].x, env.facts[TASK_TOPIC].y = nil, nil
env.facts[position] = {goal_id = "combat", phase = "positioning", x = 205, y = 120}
step(env, state)
local plan = assert(state.plan)
assert(plan[#plan].kind == "step")
env.facts[position].x = 230
step(env, state)
assert(state.plan == plan and state.params.x == 230, "retarget without losing the active edge")

-- 训练场去顶层：走向跳台时连续受伤不说明 18→19 不可达，不应封锁唯一入口。
env, state = fake_env(), {avoid = {}}
local training = dofile("bot/test/fixtures/map_104040000.lua")
env.scene = function() return {terrain = {status = "available", navigation = training}} end
env.world.map_id = 104040000
local c = env.world.character
c.x, c.y = 248, -565
set_task(env, {goal_kind = "platform", platform = 23, x = 945, y = -1105})
step(env, state)
local ascent = assert(state.plan)
assert(ascent[1].from == 18 and ascent[1].to == 19)
for _, x in ipairs({401, 588, 866}) do
    c.x, c.hp = x, c.hp - 10
    step(env, state)
    assert(state.plan == ascent and not next(state.avoid) and state.task_id)
end
assert(state.hp_loss == 30)
-- 已经行走数秒后才受击离地，按连续滞空而非整段耗时判断。
env.now = 4
step(env, state)
c.on_ground, c.y, c.hp = false, -570, 60
step(env, state)
c.on_ground, c.y = true, -565
step(env, state)
assert(state.plan == ascent and state.phase == "executing" and not next(state.avoid))

-- 训练场底层跳到绳下沿时离地超过 70px。此时没有脚下平台，仍须按住上键才能挂绳。
env, state = fake_env(), {avoid = {}}
env.scene = function() return {terrain = {status = "available", navigation = training}} end
env.world.map_id = 104040000
env.movement = function() return {max_speed = 125, max_jump_height = 77} end
env.velocity = function() return 125 end
env.player.jump = function() return true end
c = env.world.character
c.x, c.y, c.on_rope = 640, 215, false
set_task(env, {goal_kind = "platform", platform = 6, x = 630, y = -85})
step(env, state)
assert(state.edge_state.ml.phase == "grab_flight")
c.x, c.y, c.on_ground = 674, 138, false
step(env, state)
assert(not c.platform and env.calls[#env.calls].direction == "up" and state.phase == "executing")
c.x, c.on_rope = 675, true
step(env, state)
assert(state.plan[state.edge_index].kind == "rope_climb" and env.calls[#env.calls].direction == "up")
for _, y in ipairs({120, 80, 40, 0, -40}) do
    c.y = y
    step(env, state)
    assert(env.calls[#env.calls].direction == "up", "climb continuously through intermediate nodes")
end
c.y, c.on_rope, c.on_ground = -85, false, true
step(env, state)
assert(not next(state.avoid), "crossing the rope top between ticks must not block a successful climb")

print("movement executor tests passed")
