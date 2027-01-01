-- 新执行模型的调度会话（P1 内核最小版本）。
--
-- 职责：目标/任务生命周期、动作槽分配、挂起等待、执行体存活检查、结果事件消费。
-- 不写游戏输入、不做业务决策、不理解具体执行体的内部状态。
-- 所有跨会话交互都通过 env 提供的扁平标量 publish/read/event/poll；离线测试可用假 env。
local protocol = require("lib.agent.protocol")
local pool = require("lib.agent.goal_pool")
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
    value.priority, value.preempted_by = goal.priority, goal.preempted_by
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
    if goal.state == next_state and goal.reason == reason then return end
    goal.state = next_state
    goal.reason = reason
    goal.updated_at = env.now
    publish_event(env, protocol.GOAL_STATE_TOPIC, goal_event_value(goal, next_state, reason))
    if next_state ~= "pending" and next_state ~= "active" then
        goal.runtime = nil -- 挂起也不保留策略持有的地形与现场缓存。
        if next_state == "suspended" then return end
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
    local goal = state.goals[task.goal_id]
    local spec = goal.spec
    local value = task_fact(task)
    value.dispatch = state.dispatch
    value.request_kind = spec.request_kind
    if value.hunt and goal.rescan then value.rescan = true end
    if spec.controller then
        value.controller, value.epoch = spec.controller, spec.epoch
        value.request_id, value.worker = spec.request_id, env.workers[task.executor]
        -- 大量指定对象已经随主控请求发送，重复打包会挤掉任务身份并超过 1024 字节。
        value.object_ids = nil
        if not value.hunt and env.hold_input then value.hold_input = true end
    end
    return env.publish(protocol.task_topic(task.executor), value, state.config.task_ttl_ms)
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
    if task.state == "active" then publish_control(state, task, "cancel", env) end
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

local function start_tasks(state, goal, now)
    local handler = state.handlers[goal.spec.kind]
    local ok, task_specs = pcall(handler.start, goal, now)
    if not ok or type(task_specs) ~= "table" then return ok and "handler_invalid" or "handler_error" end
    for _, task_spec in ipairs(task_specs) do
        if type(task_spec) ~= "table" or not protocol.executor_name(task_spec.executor) then
            return "invalid_task"
        end
    end
    -- 重新排队时清掉已退役的编号，避免反复挂起后每拍遍历所有历史分段。
    local order = {}
    for _, id in ipairs(state.task_order) do
        if state.tasks[id] then order[#order + 1] = id end
    end
    state.task_order = order
    for _, task_spec in ipairs(task_specs) do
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
end

function M.submit_goal(state, spec, now)
    if type(spec) ~= "table" or type(spec.kind) ~= "string" then return nil, "invalid_goal" end
    if spec.priority ~= nil and type(spec.priority) ~= "number" then return nil, "invalid_priority" end
    local handler = state.handlers[spec.kind]
    if not handler or type(handler.start) ~= "function" then return nil, "unknown_kind" end
    state.next_goal = state.next_goal + 1
    local goal = {
        id = state.prefix .. "g" .. tostring(state.next_goal),
        spec = spec,
        priority = spec.priority or pool.NORMAL,
        state = "pending",
        created_at = now,
        tasks = {},
    }
    pool.insert(state, goal)
    goal.reason = start_tasks(state, goal, now)
    goal.state = goal.reason and "failed" or "active"
    return goal.id, nil
end

function M.suspend_goal(state, goal_id, env, preempted_by)
    local goal = state.goals[goal_id]
    if not goal or goal.state ~= "active" and goal.state ~= "suspended" then return end
    -- 主控明确暂停时撤销自动唤醒资格，即使当时已经因为槽冲突挂起。
    goal.preempted_by, goal.needs_rebuild = preempted_by, preempted_by ~= nil
    for _, task in ipairs(goal_tasks(state, goal_id)) do
        if task.state == "active" then publish_control(state, task, "cancel", env) end
        slots_module.release(state.slots, task.id)
        task.state = "suspended"
    end
    transition_goal(state, goal, "suspended", preempted_by and "preempted" or "interrupted", env)
    return goal.id
end

local function rebuild_goal(state, old, spec, env)
    -- 只沿用目标身份。新任务重新排队取槽，旧执行体迟到的结果不能命中新任务。
    cancel_remaining_tasks(state, old, env)
    local goal = {
        id = old.id, created_at = old.created_at, priority = old.priority, spec = spec, tasks = {},
        state = old.state, reason = old.reason, updated_at = old.updated_at,
    }
    state.goals[goal.id] = goal
    local reason = start_tasks(state, goal, env.now)
    if reason then transition_goal(state, goal, "failed", reason, env) end
    return goal
end

function M.resume_goal(state, goal_id, spec, env)
    local old = state.goals[goal_id]
    if not old or old.state ~= "suspended" or old.spec.kind ~= spec.kind then return nil, "not_suspended" end
    local goal = rebuild_goal(state, old, spec, env)
    if goal.state ~= "failed" then transition_goal(state, goal, "active", nil, env) end
    return goal.id
end

function M.cancel_goal(state, goal_id, now)
    local goal = state.goals[goal_id]
    if not goal or goal.state == "done" or goal.state == "failed" or goal.state == "cancelled" then return end
    goal.cancelled_at, goal.preempted_by = now, nil
    for _, task in ipairs(goal_tasks(state, goal_id)) do
        if task.state == "pending" or task.state == "suspended" then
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
                if task and task.executor == executor and task.state == "active"
                    and (not env.workers or item.source and item.source == env.workers[executor]) then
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

local function last_signal(state, task, env, now, expired)
    local role = task.executor
    local worker = env.workers and env.workers[role]
    if env.workers and not worker then return end
    local fact = env.read(protocol.ack_topic(role))
    local ack, source = fact and fact.value, fact and fact.session_id
    -- 共享确认和结果事件都有期限。仅回读当前受监督会话真正提交的返回值，
    -- 不把 running 本身、上上轮的确认或超预算回调当作处理证据。
    if worker and (expired or not ack or ack.dispatch ~= state.dispatch) then
        local session = env.session_status(worker)
        local receipt = session and session.accepted_return_reason
        if type(receipt) ~= "table" or receipt.task_id ~= task.id or receipt.executor ~= role then return end
        if receipt.status then
            complete_task(state, task, receipt.status, receipt.reason, env, receipt)
            return
        end
        if session.status ~= "running" then return end
        ack, source = receipt, worker
    end
    if type(ack) ~= "table" or ack.state ~= "running" or ack.task_id ~= task.id or ack.executor ~= role
        or ack.map_id ~= task.params.map_id or ack.scene_generation ~= task.params.scene_generation
        or source and source ~= ack.session_id or worker and worker ~= source or type(ack.sent_at) ~= "number"
        or ack.sent_at > now then return end
    local age = now - ack.sent_at
    if worker and ack.dispatch ~= state.dispatch then return end
    if age < protocol.ACK_TTL_MS / 1000 then return env.now - age, ack.sent_at end
    if expired and worker and ack.sent_at >= state.last_real_step then return env.now, ack.sent_at end
end

local function check_liveness(state, env)
    local stale_ms = state.config.executor_stale_ms
    -- ACK 有效期走原生时钟；失联预算只扣还没被加点、窗口等暂停排除的活动时间。
    local now = env.real_now or env.now
    local elapsed = now - (state.last_real_step or now)
    local expired = elapsed >= protocol.ACK_TTL_MS / 1000
    local gap = env.now - (state.last_step or env.now)
    -- 同一请求只有在连续慢拍、且每次仍处于失联期限内，才能按轮次而非墙钟复核。
    local slow = expired and elapsed < stale_ms / 1000 and env.workers ~= nil and gap >= protocol.ACK_TTL_MS / 1000
    for _, id in ipairs(state.task_order) do
        local task = state.tasks[id]
        if task and task.state == "active" then
            local goal = state.goals[task.goal_id]
            local hunt = task.params.hunt and #goal.tasks > 1
            local seen, sent = last_signal(state, task, env, now, expired)
            if task.state ~= "active" then goto continue end
            if expired and (hunt or env.workers) then
                -- 单次停顿不消耗缺席预算。连续低帧率下每次派发仍有一次实际处理机会，
                -- 未回应的一轮最多计入任务有效期，不能无限免除缺席。
                local missed = env.workers and task.missed_gap and not seen and math.min(gap, state.config.task_ttl_ms / 1000) or 0
                -- 换图时入口可能已经按本拍重开过门确认窗口，不能再把它推到未来。
                task.last_seen = math.min(env.now, task.last_seen + gap - missed)
                if hunt and (not slow or not task.slow or not seen) then goal.recheck_at = now end
            end
            task.missed_gap, task.slow = expired and not seen, slow
            task.confirmed_at = sent
            if seen then
                task.last_seen = math.max(task.last_seen, seen)
            end
            if env.now - task.last_seen > stale_ms / 1000 then
                complete_task(state, task, "failed", "executor_missing", env)
            end
        end
        ::continue::
    end
    state.last_step, state.last_real_step = env.now, now
    env.slow_frame = elapsed >= protocol.STATE_TTL_MS / 1000
    env.hold_input = elapsed >= stale_ms / 1000
end

-- 先核对整组冲突，再撤下可抢占的目标。拿不到独占槽时不打断其它执行体。
local function make_room(state, goal, ids, env)
    local victims
    for _, id in ipairs(ids) do
        local task = state.tasks[id]
        if task and task.state ~= "active" then
            for _, slot in ipairs(task.slots) do
                local owner = state.tasks[slots_module.owner(state.slots, slot)]
                if owner then
                    local other = state.goals[owner.goal_id]
                    if not goal.spec.can_preempt or not other.spec.preemptible or goal.priority >= other.priority then
                        if task.waiting_for ~= owner.id then
                            task.waiting_for = owner.id
                            publish_event(env, "agent.task.wait", {goal_id = goal.id, task_id = id, slot = slot,
                                priority = goal.priority, owner = owner.id, owner_goal = other.id})
                        end
                        return false, "slot_busy:" .. slot
                    end
                    victims = victims or {}
                    victims[other.id] = true
                end
            end
        end
    end
    if victims then
        for id in pairs(victims) do M.suspend_goal(state, id, env, goal.id) end
    end
    return true
end

local function activate_pending(state, env)
    for _, goal_id in ipairs(state.goal_order) do
        local goal = state.goals[goal_id]
        if goal.state ~= "active" and not goal.preempted_by then goto continue end
        -- 旧分段的护航等子任务可能已经结束。先拆出完整新组，等槽期间不重复生成编号。
        if goal.needs_rebuild then
            local preempted_by = goal.preempted_by
            goal = rebuild_goal(state, goal, goal.spec, env)
            if goal.state == "failed" then goto continue end
            goal.preempted_by = preempted_by
        end
        -- 可挂起的持续目标整组重算，未凑齐前不独占一半的槽，也不消耗短任务的等槽耐心。
        if goal.spec.preemptible and not make_room(state, goal, goal.tasks, env) then goto continue end
        if goal.preempted_by then
            goal.preempted_by = nil
            transition_goal(state, goal, "active", nil, env)
        end
        for _, id in ipairs(goal.tasks) do
            local task = state.tasks[id]
            if task and task.state == "pending" then
                local ok, reason = true, nil
                if not goal.spec.preemptible then ok, reason = make_room(state, goal, {id}, env) end
                if ok then ok, reason = slots_module.try_acquire(state.slots, task.id, task.slots) end
                if ok then
                    task.state = "active"
                    task.started_at, task.last_seen = env.now, env.now
                    task.pending_since, task.waiting_for = nil, nil
                elseif not goal.spec.preemptible and env.now - task.pending_since > state.config.resource_wait_ms / 1000 then
                    complete_task(state, task, "failed", reason or "resource_unavailable", env)
                end
            end
        end
        ::continue::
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
                if not task.confirmed_at or goal.recheck_at and task.confirmed_at < goal.recheck_at then confirmed = false end
            end
            if ready then
                if confirmed then goal.recheck_at = nil end
                goal.rescan = env.slow_frame and confirmed
                local ok, decision = pcall(handler.update, goal, env)
                if not ok then
                    if goal.spec.kind == "hunt" and protocol.is_budget_error(decision) then error(decision, 0) end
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
    state.dispatch = (state.dispatch or 0) + 1
    for _, id in ipairs(state.task_order) do
        local task = state.tasks[id]
        if task and task.state == "active" then
            publish_control(state, task, "run", env)
            local ok, reason = publish_task(state, task, env)
            if ok == false then complete_task(state, task, "failed", reason or "task_publish_failed", env) end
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
