package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- combat C2 离线用例：目标观察/攻击/朝向/射程/HP/取消，以及 attack Handler 与调度器接线。
local protocol = require("lib.agent.protocol")
local combat_executor = require("lib.combat_executor")
local attack_handler = require("lib.agent.attack_handler")
local scheduler = require("lib.agent.scheduler")

local TASK_TOPIC = protocol.task_topic("combat")
local CONTROL_TOPIC = protocol.control_topic("combat")
local RESULT_TOPIC = protocol.result_topic("combat")

local function copy(value)
    local result = {}
    for key, item in pairs(value or {}) do result[key] = item end
    return result
end

local function fake_env()
    local env = {
        now = 0,
        script_id = "combat-session",
        facts = {},
        events = {},
        calls = {},
        world = {
            ready = true,
            monsters_complete = true,
            character = {x = 10, y = 0, hp = 100, max_hp = 100},
            mobs = {{object_id = 7, x = 40, y = 0, active = true,
                attack_rect = {left = 20, right = 60, top = -40, bottom = 40}}},
        },
        raw_character = {x = 10, y = 0, hp = 100, max_hp = 100},
        facing_value = "right",
        aim_result = {"inside", nil, "right"},
    }
    function env.read(topic)
        local value = env.facts[topic]
        if value == nil then return nil end
        return {value = copy(value), session_id = "combat"}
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
        attack = function()
            env.calls[#env.calls + 1] = {action = "attack"}
            return true
        end,
        skill = function(value)
            env.calls[#env.calls + 1] = {action = "skill", value = value}
            return true
        end,
    }
    env.observe = function() return env.world end
    env.character = function() return env.raw_character end
    env.facing = function() return env.facing_value end
    env.inventory = function() return {} end
    env.attack_terrain = function() return nil end
    env.config = function() return {attack_mode = "melee"} end
    env.resolve = function() return {action = "attack"} end
    env.aim = function()
        return env.aim_result[1], env.aim_result[2], env.aim_result[3]
    end
    return env
end

local function set_task(env, overrides)
    local value = {task_id = "c1", executor = "combat", target_id = 7}
    for key, item in pairs(overrides or {}) do value[key] = item end
    env.facts[TASK_TOPIC] = value
end

local function results(env)
    local list = {}
    for _, item in ipairs(env.events) do
        if item.topic == RESULT_TOPIC then list[#list + 1] = item.value end
    end
    return list
end

-- 1) 目标在射程内：提交攻击，目标消失后 cleared，并撤下 skill。
local env, state = fake_env(), {}
set_task(env)
combat_executor.step(state, env)
combat_executor.step(state, env)
local attacked = false
for _, call in ipairs(env.calls) do
    if call.action == "attack" then attacked = true end
end
assert(attacked, "combat executor should submit attack intent")
assert(env.facts[protocol.ack_topic("combat")] ~= nil, "combat should ack the task")
env.world.mobs = {}
combat_executor.step(state, env)
local result = results(env)[1]
assert(result and result.status == "cleared", "missing target should clear the task")
local cleared_skill = false
for _, call in ipairs(env.calls) do
    if call.action == "skill" and call.value == nil then cleared_skill = true end
end
assert(cleared_skill, "combat should release skill on finish")

-- 2) 射程外：明确 out_of_range，而不是继续攻击。
env, state = fake_env(), {}
env.aim_result = {"outside", "out_of_range_y"}
set_task(env)
combat_executor.step(state, env)
result = results(env)[1]
assert(result and result.status == "out_of_range" and result.reason == "out_of_range_y",
    "outside range should be reported")

-- 3) 朝向不符：报告 need_facing，不提交攻击。
env, state = fake_env(), {}
env.aim_result = {"inside", nil, "left"}
set_task(env)
combat_executor.step(state, env)
result = results(env)[1]
assert(result and result.status == "need_facing" and result.reason == "left",
    "wrong facing should request facing")
for _, call in ipairs(env.calls) do
    assert(call.action ~= "attack", "must not attack while facing is wrong")
end

-- 4) HP 低于下限：unsafe，不提交攻击。
env, state = fake_env(), {}
env.world.character.hp = 20
set_task(env, {hp_floor = 0.5})
combat_executor.step(state, env)
result = results(env)[1]
assert(result and result.status == "unsafe", "hp floor should stop combat")
for _, call in ipairs(env.calls) do
    assert(call.action ~= "attack" and not (call.action == "skill" and call.value ~= nil),
        "must not submit attack under hp floor")
end

-- 5) 取消：撤下 skill 并返回 cancelled。
env, state = fake_env(), {}
set_task(env)
combat_executor.step(state, env)
env.facts[CONTROL_TOPIC] = {task_id = "c1", executor = "combat", action = "cancel", version = 1}
combat_executor.step(state, env)
result = results(env)[1]
assert(result and result.status == "cancelled", "cancel control should terminate combat")
cleared_skill = false
for _, call in ipairs(env.calls) do
    if call.action == "skill" and call.value == nil then cleared_skill = true end
end
assert(cleared_skill, "cancel must release skill")

-- 6) dev 临时 proximity 策略：无武器几何时按同层距离/朝向提交攻击。
env, state = fake_env(), {}
set_task(env, {range_policy = "proximity", proximity_range = 60})
combat_executor.step(state, env)
combat_executor.step(state, env)
attacked = false
for _, call in ipairs(env.calls) do
    if call.action == "attack" then attacked = true end
end
assert(attacked, "proximity policy should submit attack")
env.world.mobs = {}
combat_executor.step(state, env)
result = results(env)[1]
assert(result and result.status == "cleared", "proximity combat should clear")

-- 7) attack Handler：拆成 combat/skill 任务，cleared→done，其他→failed。
local goal = {id = "g1", spec = {kind = "attack", target = {object_id = 7, hp_floor = 0.5}}}
local tasks = attack_handler.start(goal, 0)
assert(#tasks == 1 and tasks[1].executor == "combat" and tasks[1].slots[1] == "skill")
assert(tasks[1].params.target_id == 7 and tasks[1].params.hp_floor == 0.5)
local done = attack_handler.on_result(goal, tasks[1], {status = "cleared"})
assert(done.status == "done")
local failed = attack_handler.on_result(goal, tasks[1], {status = "out_of_range"})
assert(failed.status == "failed")

-- 8) 调度器接线：attack Goal 发布 combat task，结果事件驱动 goal 完成。
local function scheduler_env()
    local senv = {now = 0, facts = {}, log = {}, queue = {}, seq = 0}
    function senv.publish(topic, value) senv.facts[topic] = {value = copy(value)}; return true end
    function senv.read(topic) return senv.facts[topic] end
    function senv.event(topic, value) senv.log[#senv.log + 1] = {topic = topic, value = copy(value)}; return #senv.log end
    function senv.poll()
        if #senv.queue == 0 then return {events = {}, next = senv.seq} end
        local batch = senv.queue
        senv.queue = {}
        return {events = batch, next = senv.seq}
    end
    return senv
end
env = scheduler_env()
state = scheduler.new({handlers = {attack = attack_handler}})
local goal_id = assert(scheduler.submit_goal(state, {kind = "attack", target = {object_id = 7}}, env.now))
scheduler.step(state, env)
local fact = env.facts[protocol.task_topic("combat")]
assert(fact and fact.value.executor == "combat" and fact.value.target_id == 7,
    "scheduler should publish combat task")
env.queue[1] = {seq = 1, topic = protocol.result_topic("combat"),
    value = {task_id = fact.value.task_id, executor = "combat", status = "cleared", target_id = 7}}
scheduler.step(state, env)
assert(scheduler.goal_status(state, goal_id).state == "done", "combat result should finish attack goal")

print("combat executor and attack handler tests passed")
