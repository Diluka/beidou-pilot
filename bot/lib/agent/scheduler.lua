-- 新执行模型的调度会话（P1 内核最小版本）。
--
-- 职责：目标/任务生命周期、动作槽分配、挂起等待、执行体存活检查、结果事件消费。
-- 不写游戏输入、不做业务决策、不理解具体执行体的内部状态。
-- 所有跨会话交互都通过 env 提供的扁平标量 publish/read/event/poll；离线测试可用假 env。
local protocol = require("lib.agent.protocol")
local slots_module = require("lib.agent.slots")

local M = {}

local DEFAULT_CONFIG = {
    resource_wait_ms = 3000,
    executor_stale_ms = 3000,
    task_ttl_ms = protocol.TASK_TTL_MS,
    control_ttl_ms = protocol.CONTROL_TTL_MS,
    state_ttl_ms = protocol.STATE_TTL_MS,
    result_ttl_ms = protocol.RESULT_TTL_MS,
}

local function copy(value)
    local result = {}
    for key, item in pairs(value or {}) do result[key] = item end
    return result
end

local function flatten(target, output)
    output = output or {}
    if type(target) == "table" then
        for key, value in pairs(target) do
            local kind = type(value)
            if kind == "boolean" or kind == "number" or kind == "string" then output[key] = value end
        end
    end
    return output
end

function M.new(options)
    options = options or {}
    local config = copy(DEFAULT_CONFIG)
    for key, value in pairs(options.config or {}) do config[key] = value end
    local state = {
        config = config,
        handlers = options.handlers or {},
        slots = slots_module.new(),
        goals = {},
        goal_order = {},
        tasks = {},
        task_order = {},
        -- 监督器可单独重启调度会话。存活的执行体不能把新 t1 当成旧任务续订。
        prefix = options.session_id and (options.session_id .. ":") or "",
        next_goal = 0,
        next_task = 0,
    }
    return state
end

local function publish_event(env, topic, value, ttl_ms)
    if type(env.event) ~= "function" then return end
    env.event(topic, value, {level = "normal", ttl_ms = ttl_ms or protocol.RESULT_TTL_MS})
end

local function goal_event_value(goal, state, reason)
    local value = {goal_id = goal.id, kind = goal.spec.kind or "unknown", state = state}
    if type(goal.spec.request_id) == "string" then value.request_id = goal.spec.request_id end
    if reason ~= nil then value.reason = tostring(reason) end
    local target = goal.spec.target
    if type(target) == "table" then
        if type(target.x) == "number" then value.x = target.x end
        if type(target.y) == "number" then value.y = target.y end
        if type(target.kind) == "string" then value.target_kind = target.kind end
    end
    return value
end

local function transition_goal(state, goal, next_state, reason, env)
    if goal.state == next_state then return end
    goal.state = next_state
    goal.reason = reason
    goal.updated_at = env.now
    publish_event(env, protocol.GOAL_STATE_TOPIC, goal_event_value(goal, next_state, reason))
    if next_state ~= "pending" and next_state ~= "active" then
        goal.runtime = nil -- 终态只保留结果，释放策略持有的地形与现场缓存。
        publish_event(env, protocol.GOAL_RESULT_TOPIC, goal_event_value(goal, next_state, reason))
    end
end

local function task_fact(task)
    local value = {
        task_id = task.id,
        executor = task.executor,
        slots = protocol.encode_slots(task.slots),
        version = protocol.VERSION,
        goal_id = task.goal_id,
    }
    for key, field in pairs(task.params or {}) do value[key] = field end
    return value
end

local function publish_task(state, task, env)
    env.publish(protocol.task_topic(task.executor), task_fact(task), state.config.task_ttl_ms)
end

local function publish_control(state, task, action, env)
    env.publish(protocol.control_topic(task.executor), {
        task_id = task.id,
        executor = task.executor,
        action = action,
        version = protocol.VERSION,
    }, state.config.control_ttl_ms)
end

local function remove_task(state, task)
    task.state = nil
    state.tasks[task.id] = nil
end

-- 目标进入终态后，同 Goal 其余并发任务（如 navigate+combat）一并收掉：
-- 先发 cancel 让执行体放键，再由调度器释放槽并移除任务。
local function cancel_remaining_tasks(state, goal, env)
    for _, id in ipairs(state.task_order) do
        local task = state.tasks[id]
        if task and task.goal_id == goal.id then
            if task.state == "active" then publish_control(state, task, "cancel", env) end
            slots_module.release(state.slots, task.id)
            remove_task(state, task)
        end
    end
end

local function complete_task(state, task, status, reason, env, payload, notify)
    if task.state ~= "pending" and task.state ~= "active" then return end
    if notify == nil then notify = true end
    slots_module.release(state.slots, task.id)
    task.state = "done"
    task.status = status
    task.reason = reason
    local goal = state.goals[task.goal_id]
    remove_task(state, task)
    if not notify or not goal or goal.state ~= "active" then return end
    local handler = state.handlers[goal.spec.kind]
    local decision
    if handler and type(handler.on_result) == "function" then
        local ok, result = pcall(handler.on_result, goal, task, {
            status = status,
            reason = reason,
            payload = payload,
        }, env.now)
        if ok then
            decision = result
        else
            transition_goal(state, goal, "failed", "handler_error", env)
            cancel_remaining_tasks(state, goal, env)
            return
        end
    else
        decision = {status = status == "done" and "done" or "failed", reason = reason}
    end
    if type(decision) == "table" and (decision.status == "done" or decision.status == "failed") then
        transition_goal(state, goal, decision.status, decision.reason, env)
        cancel_remaining_tasks(state, goal, env)
    end
end

local function goal_tasks(state, goal_id)
    local tasks = {}
    for _, id in ipairs(state.task_order) do
        local task = state.tasks[id]
        if task and task.goal_id == goal_id then tasks[#tasks + 1] = task end
    end
    return tasks
end

function M.submit_goal(state, spec, now)
    if type(spec) ~= "table" or type(spec.kind) ~= "string" then return nil, "invalid_goal" end
    local handler = state.handlers[spec.kind]
    if not handler or type(handler.start) ~= "function" then return nil, "unknown_kind" end
    state.next_goal = state.next_goal + 1
    local goal = {
        id = state.prefix .. "g" .. tostring(state.next_goal),
        spec = spec,
        state = "pending",
        created_at = now,
        tasks = {},
    }
    state.goals[goal.id] = goal
    state.goal_order[#state.goal_order + 1] = goal.id
    local ok, task_specs = pcall(handler.start, goal, now)
    if not ok or type(task_specs) ~= "table" then
        goal.state = "failed"
        goal.reason = ok and "handler_invalid" or "handler_error"
        return goal.id, nil
    end
    for _, task_spec in ipairs(task_specs) do
        if type(task_spec) ~= "table" or not protocol.executor_name(task_spec.executor) then
            goal.state = "failed"
            goal.reason = "invalid_task"
            return goal.id, nil
        end
        state.next_task = state.next_task + 1
        local task = {
            id = state.prefix .. "t" .. tostring(state.next_task),
            goal_id = goal.id,
            executor = task_spec.executor,
            slots = task_spec.slots or {},
            params = task_spec.params or {},
            state = "pending",
            created_at = now,
            pending_since = now,
            last_seen = now,
        }
        state.tasks[task.id] = task
        state.task_order[#state.task_order + 1] = task.id
        goal.tasks[#goal.tasks + 1] = task.id
    end
    goal.state = "active"
    return goal.id, nil
end

function M.cancel_goal(state, goal_id, now)
    local goal = state.goals[goal_id]
    if not goal or goal.state == "done" or goal.state == "failed" or goal.state == "cancelled" then return end
    goal.cancelled_at = now
    for _, task in ipairs(goal_tasks(state, goal_id)) do
        if task.state == "pending" then
            slots_module.release(state.slots, task.id)
            remove_task(state, task)
        else
            -- 先让执行体看到取消；本 tick 末尾统一结束任务。
            task.cancel_requested = true
        end
    end
    goal.state = "cancelling"
end

local function consume_events(state, env)
    if type(env.poll) ~= "function" then return end
    for _ = 1, 2 do
        local batch = env.poll()
        if type(batch) ~= "table" or type(batch.events) ~= "table" or #batch.events == 0 then return end
        for _, item in ipairs(batch.events) do
            local executor = item.topic and item.topic:match("^agent%.result%.([a-z][a-z0-9_]*)$")
            local value = type(item.value) == "table" and item.value or nil
            if executor and value and type(value.task_id) == "string" then
                local task = state.tasks[value.task_id]
                if task and task.executor == executor and task.state ~= nil then
                    local status = value.status
                    if type(status) ~= "string" or status == "" then status = "failed" end
                    local goal = state.goals[task.goal_id]
                    local cancelling = goal and goal.state == "cancelling"
                    complete_task(state, task, status, value.reason, env, value, not cancelling)
                end
            end
        end
    end
end

local function last_signal(task, env, recheck_at)
    local fact = env.read(protocol.ack_topic(task.executor))
    local ack = fact and fact.value
    if task.params.hunt then
        -- 只认执行体本拍续发的 ACK；业务反馈的短 TTL 与存活无关。
        if type(ack) ~= "table" or ack.state ~= "running" or ack.task_id ~= task.id or ack.executor ~= task.executor
            or ack.map_id ~= task.params.map_id or ack.scene_generation ~= task.params.scene_generation
            or fact.session_id and fact.session_id ~= ack.session_id or type(ack.sent_at) ~= "number"
            or recheck_at and ack.sent_at < recheck_at then return end
        -- 原生时钟跨会话可比。折回调度器自己的活动时钟，重读同一条不会延后超时。
        local age = (env.real_now or env.now) - ack.sent_at
        if age >= 0 and age < protocol.ACK_TTL_MS / 1000 then return env.now - age, fact.session_id end
    else
        local state = env.read(protocol.state_topic(task.executor))
        if state and type(state.value) == "table" and state.value.task_id == task.id then return env.now, state.session_id end
        if type(ack) == "table" and ack.task_id == task.id then return env.now, fact.session_id end
    end
end

local function check_liveness(state, env)
    local stale_ms = state.config.executor_stale_ms
    -- ACK 有效期走原生时钟；失联预算只扣还没被加点、窗口等暂停排除的活动时间。
    local now = env.real_now or env.now
    local expired = state.last_real_step and now - state.last_real_step >= protocol.ACK_TTL_MS / 1000
    local gap = env.now - (state.last_step or env.now)
    state.last_step, state.last_real_step = env.now, now
    for _, id in ipairs(state.task_order) do
        local task = state.tasks[id]
        if task and task.state == "active" then
            local goal = state.goals[task.goal_id]
            -- 双执行体狩猎中，调度本身整段错过了 ACK 的有效期。仅扣除无法交换确认的间隔，
            -- 不清零之前已累计的失联时间，也不把停顿或会话存活算作新 ACK。
            if task.params.hunt and #goal.tasks > 1 and expired then
                goal.recheck_at = now
                task.unobserved = (task.unobserved or 0) + gap
            end
            local seen, session = last_signal(task, env, goal.recheck_at)
            if goal.recheck_at then task.reconfirmed = seen ~= nil end
            if seen then
                task.last_seen = math.max(task.last_seen, seen)
                task.session_id = session or task.session_id
                task.unobserved = nil
            end
            if env.now - task.last_seen - (task.unobserved or 0) > stale_ms / 1000 then
                complete_task(state, task, "failed", "executor_missing", env)
            end
        end
    end
end

local function activate_pending(state, env)
    local wait_ms = state.config.resource_wait_ms
    for _, id in ipairs(state.task_order) do
        local task = state.tasks[id]
        if task and task.state == "pending" then
            local ok, reason = slots_module.try_acquire(state.slots, task.id, task.slots)
            if ok then
                task.state = "active"
                task.started_at = env.now
                task.last_seen = env.now
                task.pending_since = nil
                publish_control(state, task, "run", env)
                publish_task(state, task, env)
            elseif env.now - (task.pending_since or env.now) > wait_ms / 1000 then
                complete_task(state, task, "failed", reason or "resource_unavailable", env)
            end
        end
    end
end

-- 长期目标的处理器可在所有任务拿到槽后按拍更新指令。调度器不参与业务选点。
local function update_handlers(state, env)
    for _, id in ipairs(state.goal_order) do
        local goal = state.goals[id]
        local handler = goal and goal.state == "active" and state.handlers[goal.spec.kind]
        if handler and handler.update then
            local ready, confirmed = true, true
            for _, task_id in ipairs(goal.tasks) do
                local task = state.tasks[task_id]
                if not task or task.state ~= "active" then ready = false; break end
                if goal.recheck_at and not task.reconfirmed then confirmed = false end
            end
            if ready then
                if confirmed then goal.recheck_at = nil end
                local ok, decision = pcall(handler.update, goal, env)
                if not ok then
                    publish_event(env, "agent.handler_error", {goal_id = id, reason = tostring(decision):sub(1, 240)})
                    decision = {status = "failed", reason = "handler_error"}
                end
                if decision then
                    transition_goal(state, goal, decision.status, decision.reason, env)
                    cancel_remaining_tasks(state, goal, env)
                end
            end
        end
    end
end

local function finish_cancelling(state, env)
    for _, goal_id in ipairs(state.goal_order) do
        local goal = state.goals[goal_id]
        if goal and goal.state == "cancelling" then
            local remaining = false
            for _, task in ipairs(goal_tasks(state, goal_id)) do
                if task.state == "active" and task.cancel_requested then
                    publish_control(state, task, "cancel", env)
                    complete_task(state, task, "cancelled", "goal_cancelled", env, nil, false)
                elseif task.state == "pending" then
                    slots_module.release(state.slots, task.id)
                    remove_task(state, task)
                elseif task.state ~= nil then
                    remaining = true
                end
            end
            if not remaining then transition_goal(state, goal, "cancelled", "goal_cancelled", env) end
        end
    end
end

function M.step(state, env)
    if type(state) ~= "table" or type(env) ~= "table" then return false, "invalid_context" end
    env.now = tonumber(env.now) or 0
    consume_events(state, env)
    finish_cancelling(state, env)
    check_liveness(state, env)
    activate_pending(state, env)
    update_handlers(state, env)
    for _, id in ipairs(state.task_order) do
        local task = state.tasks[id]
        if task and task.state == "active" then
            publish_control(state, task, "run", env)
            publish_task(state, task, env)
        end
    end
    return true
end

function M.goal_status(state, goal_id)
    local goal = state.goals[goal_id]
    if not goal then return nil end
    return {state = goal.state, reason = goal.reason, id = goal.id, kind = goal.spec.kind}
end

return M
