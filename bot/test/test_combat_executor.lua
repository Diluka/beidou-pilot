package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- combat #816 契约：directive 三模式共用路径、锁定/重选、死区自纠错、技能优先与
-- need_escape、HP 下限/取消，以及 attack Handler 与调度器接线。
local protocol = require("lib.agent.protocol")
local executor = require("lib.combat.executor")
local directive = require("lib.combat.directive")
local dead_zone = require("lib.combat.dead_zone")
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

local function mob(object_id, x, y, hp_percent)
    return {
        object_id = object_id, x = x, y = y, active = true, hp_percent = hp_percent,
        attack_rect = {left = x - 20, right = x + 20, top = y - 30, bottom = y + 30},
    }
end

local function fake_env()
    local env = {
        now = 0,
        script_id = "combat-session",
        facts = {},
        events = {},
        calls = {},
        facing_value = "right",
        aim_result = {"inside", nil, "right"},
        config_value = {attack_mode = "melee"},
        world = {
            ready = true,
            map_id = 100,
            monsters_complete = true,
            character = {x = 100, y = 0, hp = 100, max_hp = 100, mp = 100, skills = {}},
            mobs = {mob(7, 140, 0, 100)},
        },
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
    env.character = function() return env.world.character end
    env.facing = function() return env.facing_value end
    env.inventory = function() return {} end
    env.attack_terrain = function() return nil end
    env.resolve = function()
        local config = env.config_value
        local mode = config.attack_mode or "melee"
        if mode == "skill" then
            local cost = tonumber(config.skill_mp_cost) or 10
            if type(env.world.character.mp) ~= "number" then
                return {status = "unknown", reason = "mp_unknown"}
            end
            if env.world.character.mp >= cost then
                return {action = "skill", skill_id = config.attack_skill_id, effects = {}}
            end
            return nil, "mp_insufficient"
        end
        return {action = "attack"}
    end
    env.aim = function()
        return env.aim_result[1], env.aim_result[2], env.aim_result[3]
    end
    return env
end

local function set_task(env, params)
    local value = {task_id = "c1", executor = "combat", goal_id = "g1"}
    for key, item in pairs(params or {}) do value[key] = item end
    env.facts[TASK_TOPIC] = value
    return value
end

local function region(left, top, right, bottom)
    return {
        region_left = left, region_top = top, region_right = right, region_bottom = bottom,
    }
end

local function results(env)
    local list = {}
    for _, item in ipairs(env.events) do
        if item.topic == RESULT_TOPIC then list[#list + 1] = item.value end
    end
    return list
end

local function events_named(env, name)
    local list = {}
    for _, item in ipairs(env.events) do
        if item.topic == name then list[#list + 1] = item.value end
    end
    return list
end

local function attacks(env)
    local count = 0
    for _, call in ipairs(env.calls) do
        if call.action ~= "skill" or call.value ~= nil then count = count + 1 end
    end
    return count
end

local function skill_released(env)
    for _, call in ipairs(env.calls) do
        if call.action == "skill" and call.value == nil then return true end
    end
    return false
end

local function step(env, state, seconds)
    env.now = env.now + (seconds or 0.1)
    return executor.step(state, env)
end

-- 1) area_continuous：区域内多个目标选最近；同 Goal 更新 directive 不产生新 accept。
local function task_region(mode, left, top, right, bottom)
    return {mode = mode, region_left = left, region_top = top, region_right = right, region_bottom = bottom}
end

local env, state = fake_env(), {}
do
    local filter = require("lib.combat.mob_filter")
    local many = {}
    for i = 1, 32 do many[i] = tostring(2147483648-i) end
    assert(filter.parse(table.concat(many, ","))[2147483647])
    for _, invalid in ipairs({"", "1,1", "012", "1,", ",2", "1,,2", "0", "3.1", "1e2", "1, 2", "-3",
        "2147483648", table.concat(many, ",")..",1", true}) do
        assert(select(2,filter.parse(invalid)) == "invalid_mob_ids")
    end
    for _, mode in ipairs({"area_continuous", "area_single"}) do
        local e, s = fake_env(), {}
        local task = task_region(mode,80,-50,220,50)
        task.mob_ids = "100101,130101"
        e.world.mobs = {mob(1,115,0,100),mob(2,180,0,100),mob(3,104,0,100)}
        e.world.mobs[1].template_id, e.world.mobs[2].template_id = 100100, 100101
        set_task(e,task)
        assert(step(e,s) and s.target_id == 2)
        e.world.mobs[2] = mob(12,183,0,100)
        e.world.mobs[2].template_id = 130101
        assert(step(e,s,1.1))
        if mode == "area_single" then assert(results(e)[1].status == "cleared")
        else assert(s.target_id == 12 and #results(e) == 0) end
    end
end
env.world.mobs = {mob(7, 180, 0, 100), mob(9, 130, 0, 100)}
set_task(env, task_region("area_continuous", 80, -50, 220, 50))
step(env, state)
local accepted = events_named(env, "combat.accept")
assert(#accepted == 1, "new task must accept once")
local attack_events = events_named(env, "combat.attack")
assert(#attack_events == 1 and attack_events[1].target_id == 9, "nearest target should be attacked")
step(env, state)
assert(#events_named(env, "combat.accept") == 1, "directive updates must not re-accept the goal")
env.facts[TASK_TOPIC].region_right = 260
env.facts[TASK_TOPIC].version = 2
step(env, state)
assert(#events_named(env, "combat.accept") == 1, "directive update must keep the same combat goal")

-- 2) area_single：锁定目标；区域微调不换目标；epoch 变化后重选。
env, state = fake_env(), {}
env.world.mobs = {mob(7, 180, 0, 100), mob(9, 130, 0, 100)}
set_task(env, {mode = "area_single", selection_epoch = 1, region_left = 80, region_top = -50,
    region_right = 220, region_bottom = 50})
step(env, state)
attack_events = events_named(env, "combat.attack")
assert(attack_events[1].target_id == 9, "area_single should lock the nearest target")
env.world.mobs[2].x = 200
step(env, state)
attack_events = events_named(env, "combat.attack")
assert(attack_events[#attack_events].target_id == 9, "locked target must survive region tweaks")
set_task(env, {mode = "area_single", selection_epoch = 2, region_left = 80, region_top = -50,
    region_right = 220, region_bottom = 50})
step(env, state)
attack_events = events_named(env, "combat.attack")
assert(attack_events[#attack_events].target_id == 9, "epoch change reselects current nearest target")

-- 3) objects 模式：只打显式 object_ids。
env, state = fake_env(), {}
env.world.mobs = {mob(7, 140, 0, 100), mob(9, 110, 0, 100)}
env.world.mobs[1].can_fly = true
set_task(env, {mode = "objects", object_ids = "7"})
step(env, state)
attack_events = events_named(env, "combat.attack")
assert(#attack_events == 1 and attack_events[1].target_id == 7, "objects mode must use explicit ids")
assert(attack_events[1].can_fly and attack_events[1].target_x == 140 and attack_events[1].target_y == 0)
env.world.mobs = {mob(9, 110, 0, 100)}
step(env, state)
local result = results(env)[1]
assert(result and result.status == "cleared" and result.mode == "objects", "objects mode clears when ids gone")

-- 4) directive 缺失：释放 skill 等待，不猜测旧区域。
env, state = fake_env(), {}
set_task(env, {directive_topic = "agent.combat.directive"})
step(env, state)
assert(skill_released(env), "missing directive must release skill")
local idle_attacks = attacks(env)
assert(idle_attacks == 0, "missing directive must not attack")
assert(#results(env) == 0, "missing directive must not finish the goal")

-- 5) 共享事实 directive：归属不匹配忽略、匹配后同一路径执行。
env, state = fake_env(), {}
set_task(env, {directive_topic = "agent.combat.directive"})
env.facts["agent.combat.directive"] = {task_id = "other", mode = "area_continuous",
    region_left = 80, region_top = -50, region_right = 220, region_bottom = 50, version = 1}
step(env, state)
assert(attacks(env) == 0, "directive from another task must be ignored")
env.facts["agent.combat.directive"] = {task_id = "c1", goal_id = "g1", map_id = 100,
    mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50, version = 1}
step(env, state)
assert(attacks(env) == 1, "matching shared directive must attack through the same path")

-- 6) 死区：连续 3 次可观察的无掉血攻击写入样本，之后同关系不再重复出手。
env, state = fake_env(), {}
env.world.mobs = {mob(7, 140, 0, 100)}
local hit_skill = 2001005
env.config_value = {attack_mode = "skill", attack_skill_id = hit_skill, skill_mp_cost = 10}
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50})
for _ = 1, 3 do
    step(env, state)
    step(env, state, 0.2)
end
local samples = dead_zone.samples(state.dead_zone, hit_skill)
assert(#samples == 1, "three observable no-drop attacks must record one dead zone sample")
local before = attacks(env)
step(env, state)
assert(attacks(env) == before, "covered dead zone must stop re-attacking")
assert(#events_named(env, "combat.dead_zone_blocked") >= 1, "blocked attack must be reported")
-- 换图清空
env.world.map_id = 200
env.world.mobs = {mob(7, 140, 0, 100)}
step(env, state)
assert(#dead_zone.samples(state.dead_zone, hit_skill) == 0, "map change must clear dead zone samples")
-- HP 不可观测：只记 hit_unknown，不产生样本
env.world.map_id = 300
env.world.mobs = {mob(7, 140, 0, nil)}
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50})
for _ = 1, 3 do
    step(env, state)
    step(env, state, 0.2)
end
assert(#dead_zone.samples(state.dead_zone, hit_skill) == 0, "unknown hp must not create samples")

-- 7) 掉血判定：目标 HP 下降记命中，不累计死区。
env, state = fake_env(), {}
env.config_value = {attack_mode = "skill", attack_skill_id = hit_skill, skill_mp_cost = 10}
env.world.mobs = {mob(7, 140, 0, 100)}
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50})
step(env, state)
env.world.mobs[1].hp_percent = 70
step(env, state, 0.2)
local hits = events_named(env, "combat.hit")
assert(#hits == 1 and hits[1].killed == 0, "hp drop must be observed as a hit")
assert(#dead_zone.samples(state.dead_zone, hit_skill) == 0, "hit must reset dead zone misses")

-- 8) MP 不足：need_escape，且不转普攻。
env, state = fake_env(), {}
env.config_value = {attack_mode = "skill", attack_skill_id = hit_skill, skill_mp_cost = 50}
env.world.character.mp = 10
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50})
step(env, state)
result = results(env)[1]
assert(result and result.status == "need_escape" and result.reason == "mp_insufficient",
    "insufficient mp must report need_escape")
assert(attacks(env) == 0, "insufficient mp must not fall back to basic attack")

-- 9) 有技能但配置不了单体技能：不拿普攻顶替。
env, state = fake_env(), {}
env.config_value = {attack_mode = "skill", attack_skill_id = hit_skill, skill_mp_cost = 10}
env.world.character.skills = {["4101004"] = {level = 20}}
env.world.character.mp = 5
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50})
step(env, state)
result = results(env)[1]
assert(result and result.status == "need_escape", "no single skill must report need_escape")

-- 10) 朝向不符：报告 need_facing，不提交攻击。
env, state = fake_env(), {}
env.aim_result = {"inside", nil, "left"}
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50})
step(env, state)
assert(attacks(env) == 0, "wrong facing must not attack")
local facing_state = env.facts[protocol.state_topic("combat")]
assert(facing_state and facing_state.phase == "need_facing", "wrong facing must publish need_facing state")

-- 11) 射程外：保持 Goal 等待，由 Handler 组合 movement，而不是失败结束。
env, state = fake_env(), {}
env.aim_result = {"outside", "out_of_range_x"}
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50})
step(env, state)
assert(#results(env) == 0, "out of range must keep the battle goal alive")
local out_state = env.facts[protocol.state_topic("combat")]
assert(out_state and out_state.phase == "outside", "out of range must publish a state")

-- 12) HP 下限与取消。
env, state = fake_env(), {}
env.world.character.hp = 20
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50, hp_floor = 0.5})
step(env, state)
result = results(env)[1]
assert(result and result.status == "unsafe", "hp floor must finish unsafe")
env, state = fake_env(), {}
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50})
step(env, state)
env.facts[CONTROL_TOPIC] = {task_id = "c1", executor = "combat", action = "cancel", version = 1}
step(env, state)
result = results(env)[1]
assert(result and result.status == "cancelled", "cancel control must terminate combat")
assert(skill_released(env), "cancel must release skill")

-- 接单和取消在同一拍可见时，即使普通执行器刚重启也不允许攻击或确认存活。
do
    local e, s = fake_env(), {}
    set_task(e, {mode = "objects", object_ids = "7", dispatch = 1})
    e.facts[CONTROL_TOPIC] = {task_id = "c1", action = "cancel"}
    assert(step(e, s) and attacks(e) == 0 and not e.facts[protocol.ack_topic("combat")])
    assert(e.receipt.task_id == "c1" and e.receipt.status == "cancelled" and e.receipt.reason == "goal_cancelled")
    e.facts[CONTROL_TOPIC] = nil
    assert(step(e, s) and attacks(e) == 0 and #results(e) == 1)
end

-- 快捷战斗已等 14 秒，接着出现百秒长帧，任务过期一拍再续。保留原等待预算。
do
    local e, s = fake_env(), {}
    local ack = protocol.ack_topic("combat")
    local task = set_task(e, {mode = "objects", object_ids = "7", positioning = true, dispatch = 1})
    e.real_now, e.aim_result = 1, {"inside", nil, "left"}
    assert(step(e, s, 0.5) and e.facts[ack].sent_at == 1)
    for i = 1, 28 do
        task.dispatch, e.real_now = i + 1, e.real_now + 0.5
        assert(step(e, s, 0.5) and e.facts[ack].sent_at == e.real_now and e.receipt.dispatch == i + 1)
    end
    e.facts[ack], e.facts[TASK_TOPIC], e.real_now = nil, nil, e.real_now + 106
    assert(step(e, s, 106) and not e.facts[ack] and skill_released(e))
    e.facts[TASK_TOPIC], task.dispatch, e.real_now = task, 30, e.real_now + 0.5
    assert(step(e, s, 0.5) and e.facts[ack].sent_at == e.real_now and not results(e)[1])
    e.real_now = e.real_now + 40
    assert(step(e, s, 40) and not results(e)[1])
    e.facts[ack], e.real_now = nil, e.real_now + 0.75
    assert(step(e, s, 0.75) and not e.facts[ack])
    assert(e.receipt.reason == "attack_stalled" and results(e)[1].reason == "attack_stalled")
end

-- 慢调度下一次调用前，主控已经取消了战斗：旧任务虽尚在 TTL 内，也须马上撤攻击。
do
    local e, s = fake_env(), {}
    e.controller, e.scheduler = "combat", "combat"
    set_task(e, {mode = "objects", controller = e.controller, worker = e.script_id,
        request_kind = "combat", request_id = "old"})
    e.facts["agent.goal.request"] = {kind = "combat", request_id = "old", object_ids = "7"}
    assert(step(e, s) and attacks(e) == 1)
    e.facts["agent.goal.cancel"] = {request_id = "old"}
    e.facts[protocol.ack_topic("combat")] = nil
    assert(step(e, s) and skill_released(e) and attacks(e) == 1 and not e.facts[protocol.ack_topic("combat")])
    assert(step(e, s, 2.1) and e.receipt.reason == "task_lost" and not e.facts[protocol.ack_topic("combat")])
end

-- 复帧时原目标已绕到另一侧，放下旧攻击，等真实朝向正确再继续，不补发错过的拍。
do
    local e, s = fake_env(), {}
    set_task(e, {mode = "objects", object_ids = "7", positioning = true})
    e.real_now = 1
    assert(step(e, s) and attacks(e) == 1)
    e.world.mobs[1], e.aim_result, e.real_now = mob(7, 60, 0, 100), {"inside", nil, "left"}, 107
    assert(step(e, s, 106) and s.phase == "need_facing" and s.reason == "left")
    assert(skill_released(e) and attacks(e) == 1 and not results(e)[1])
    e.facing_value, e.real_now = "left", 107.1
    assert(step(e, s) and attacks(e) == 2 and s.attack_direction == "left")
end

-- 13) directive 解析：非法模式/区域/对象列表被拒绝。
assert(select(2, directive.parse_object_ids("7,9")) == nil)
assert(select(2, directive.parse_object_ids("7,x")) == "object_ids_invalid")
assert(select(2, directive.parse_object_ids("")) == "object_ids_missing")
local bad_mode = directive.resolve({}, {}, {map_id = 1}, {read = function() return nil end})
assert(bad_mode == nil)

-- 14) attack Handler：内联 directive 拆成唯一 combat task；cleared→done，其余 failed。
local handler_goal = {id = "g1", spec = {kind = "attack", directive = {
    mode = "area_single", region_left = 1, region_top = 2, region_right = 3, region_bottom = 4,
    selection_epoch = 1, object_ids = nil, map_id = 100,
}, hp_floor = 0.5}}
local tasks = attack_handler.start(handler_goal, 0)
assert(#tasks == 1 and tasks[1].executor == "combat" and tasks[1].slots[1] == "skill")
assert(tasks[1].params.mode == "area_single" and tasks[1].params.region_left == 1)
assert(tasks[1].params.hp_floor == 0.5)
assert(attack_handler.on_result(handler_goal, tasks[1], {status = "cleared"}).status == "done")
-- 快捷战斗的移动任务跟随同一 Goal 的战斗站位。
local approach_goal = {id = "g1", spec = {kind = "attack", positioning = true,
    directive = {mode = "area_continuous", region_left = 0, region_top = -50, region_right = 200,
        region_bottom = 50, map_id = 100}}}
local approach_tasks = attack_handler.start(approach_goal, 0)
assert(#approach_tasks == 2 and approach_tasks[1].executor == "movement"
    and approach_tasks[1].slots[1] == "move" and approach_tasks[1].params.position_topic == protocol.state_topic("combat"),
    "approach point should add a movement task before combat")
assert(attack_handler.on_result(approach_goal, approach_tasks[1], {status = "arrived"}) == nil,
    "arriving at the approach point must keep the combat goal active")
local approach_failed = attack_handler.on_result(approach_goal, approach_tasks[1], {status = "blocked", reason = "no_path"})
assert(approach_failed.status == "failed" and approach_failed.reason == "approach_no_path")
local cleared = attack_handler.on_result(approach_goal, approach_tasks[2], {status = "cleared"})
assert(cleared.status == "done")
local failed = attack_handler.on_result(handler_goal, tasks[1], {status = "need_escape", reason = "mp_insufficient"})
assert(failed.status == "failed" and failed.reason == "mp_insufficient")

-- 15) 调度器接线：attack Goal 发布 combat task，结果事件驱动 goal 完成。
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
local senv = scheduler_env()
local agent = scheduler.new({handlers = {attack = attack_handler}})
local goal_id = assert(scheduler.submit_goal(agent, {kind = "attack", directive = {
    mode = "objects", object_ids = "7", map_id = 100}}, senv.now))
scheduler.step(agent, senv)
local task_fact = senv.facts[TASK_TOPIC]
assert(task_fact and task_fact.value.executor == "combat" and task_fact.value.object_ids == "7",
    "scheduler should publish combat task")
senv.queue[1] = {seq = 1, topic = RESULT_TOPIC,
    value = {task_id = task_fact.value.task_id, executor = "combat", status = "cleared", target_id = 7}}
scheduler.step(agent, senv)
assert(scheduler.goal_status(agent, goal_id).state == "done", "combat result should finish attack goal")

print("combat directive/executor and attack handler tests passed")

-- 16) dev 技能代理：直给技能 + proximity 射程，仍走真实 MP 检查；不写 move。
env, state = fake_env(), {}
env.world.character.mp = 100
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50, proximity_range = 60, skill_id = 4101002})
step(env, state)
local skill_calls = 0
for _, call in ipairs(env.calls) do
    if call.action == "skill" and call.value == 4101002 then skill_calls = skill_calls + 1 end
end
assert(skill_calls == 1, "dev skill proxy must cast the configured single skill")
env, state = fake_env(), {}
env.world.character.mp = 3
set_task(env, {mode = "area_continuous", region_left = 80, region_top = -50, region_right = 220,
    region_bottom = 50, proximity_range = 60, skill_id = 4101002})
step(env, state)
result = results(env)[1]
assert(result and result.status == "need_escape" and result.reason == "mp_insufficient",
    "dev skill proxy must stop on insufficient mp instead of basic attack")

print("combat dev skill proxy tests passed")
