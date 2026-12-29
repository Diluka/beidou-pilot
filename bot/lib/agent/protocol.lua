-- Agent 跨会话协议。
--
-- 调度与执行体通过共享事实、事件和原生已提交回执交换扁平标量，
-- 不传 Lua 表对象、不直接调用。本模块只负责主题名、版本和字段编码，不持有状态。
local M = {}

M.VERSION = 1
M.TASK_TTL_MS = 1000
M.STATE_TTL_MS = 500
-- 前方威胁只在当前行走段有效，不能沿用普通状态的半秒缓存。
M.ESCORT_TTL_MS = 150
M.ACK_TTL_MS = 1000
M.CONTROL_TTL_MS = 1000
M.RESULT_TTL_MS = 5000
M.ALLOCATION_TOPIC = "agent.profession.allocating"
M.EQUIPMENT_TOPIC = "agent.equipment.changing"
M.CONDITION_TOPIC = "agent.condition.exclusive"
M.DIALOG_TOPIC = "agent.dialog.recovering"
M.REFUGE_TOPIC = "agent.profession.refuge"
M.WORKERS_TOPIC = "agent.workers"

-- @tick.overrun skip 不提交本拍共享事实、事件或回执，Lua 内存却会保留。
-- 让原生预算钩子穿过 pcall，避免把未提交的失败留作同一任务不可重入的终态。
function M.is_budget_error(reason)
    return type(reason) == "string" and (reason == "tick execution budget exceeded"
        or reason:match(":%d+: tick execution budget exceeded$") ~= nil)
end

-- 主控被原生运行时终止时已经不能执行清理；执行体自行结束，避免阻塞下次启动。
function M.bounded(run, controller, scheduler)
    return {context = {}, main = function(ctx)
        local parent = ctx.tick.session_status(controller)
        if not parent or parent.status ~= "running" then return "done", "manager_ended" end
        if scheduler then
            -- 调度器重建后追加在旧执行器后面。旧执行器退出，主控按正常监督流程补齐，
            -- 否则每轮间隔超过任务期限时会永远先读到过期任务，再等到派发。
            local supervisors = ctx.shared.read(M.WORKERS_TOPIC)
            if supervisors and supervisors.session_id == controller and supervisors.value.scheduler ~= scheduler then
                return "done", "scheduler_changed"
            end
        end
        ctx.state.controller, ctx.state.scheduler = controller, scheduler
        return run(ctx)
    end}
end

-- 加点、换装、复活和补技能期间三个执行会话不互发心跳，不计入失联、等槽或移动卡住的计时。
function M.active_time(context)
    local state, now = context.state, context.tick.time
    local fact = context.shared.read(M.ALLOCATION_TOPIC)
    if not fact or fact.value ~= true then fact = context.shared.read(M.CONDITION_TOPIC) end
    if not fact or fact.value ~= true then fact = context.shared.read(M.EQUIPMENT_TOPIC) end
    if not fact or fact.value ~= true then fact = context.shared.read(M.DIALOG_TOPIC) end
    -- 脚本中心可能比续启主控晚一拍出现。执行体也按当拍窗口放键，避免把输入阻塞误报为无路。
    local dialog = context.game and context.game.dialog
    if fact and fact.value == true or dialog and dialog.npc_id == 9900001 and dialog.dialog_open then
        state.paused_at = state.paused_at or now
        return nil
    end
    if state.paused_at then
        state.paused_seconds = (state.paused_seconds or 0) + (now - state.paused_at)
        state.paused_at = nil
    end
    return now - (state.paused_seconds or 0)
end

local EXECUTOR_PATTERN = "^[a-z][a-z0-9_]*$"

function M.executor_name(executor)
    return type(executor) == "string" and executor:match(EXECUTOR_PATTERN) ~= nil
end

local function topic(role, executor)
    return "agent." .. role .. "." .. executor
end

function M.task_topic(executor)
    return topic("task", executor)
end

function M.control_topic(executor)
    return topic("control", executor)
end

function M.ack_topic(executor)
    return topic("ack", executor)
end

-- 快执行器可能在主控切换意图后、调度下次调用前先运行。只有当前主控仍在续订的
-- 同一请求（避险用待机代次）可以执行。单独启动的调试任务没有主控绑定。
function M.current_task(env, task, source)
    if not task.controller then return not env.controller end
    if env.controller ~= task.controller or env.scheduler ~= source or task.worker ~= env.script_id then return false end
    local fact = env.read("agent.goal.request")
    local request = fact and fact.value
    if not request or fact.session_id ~= task.controller or request.kind ~= task.request_kind then return false end
    if task.epoch then return request.epoch == task.epoch and request end
    if not task.request_id or request.request_id ~= task.request_id then return false end
    local cancel = env.read("agent.goal.cancel")
    if cancel and cancel.session_id == task.controller and cancel.value.request_id == task.request_id then return false end
    return request
end

-- 已提交的终态须留到下一项任务（结果事件也会过期）。普通确认仅返回本次的，
-- 下一次没有处理任务时不能继续把旧确认当作新信号。
function M.receipt(state, env)
    if env.receipt then state.result = env.receipt.status and env.receipt or nil end
    return env.receipt or state.result
end

-- 处理回执不是站位或攻击许可。轮次仅由调度器产生，回调未提交时不能用于复核。
function M.ack(env, task)
    local ack = {
        task_id = task.task_id, executor = task.executor, session_id = tostring(env.script_id or ""), state = "running",
        map_id = task.map_id, scene_generation = task.scene_generation, sent_at = env.real_now or env.now,
        dispatch = task.dispatch,
    }
    if env.publish(M.ack_topic(task.executor), ack, M.ACK_TTL_MS) then env.receipt = ack end
end

function M.state_topic(executor)
    return topic("state", executor)
end

function M.result_topic(executor)
    return topic("result", executor)
end

M.GOAL_STATE_TOPIC = "agent.goal.state"
M.GOAL_RESULT_TOPIC = "agent.goal.result"

function M.encode_slots(slots)
    if type(slots) ~= "table" then return "" end
    return table.concat(slots, ",")
end

function M.decode_slots(text)
    local slots = {}
    if type(text) ~= "string" or text == "" then return slots end
    for slot in text:gmatch("[^,]+") do
        if slot ~= "" then slots[#slots + 1] = slot end
    end
    return slots
end

-- 共享事实和事件值只支持浅层标量；本函数用于在发布前发现嵌套表。
function M.flat(value)
    if type(value) ~= "table" then return false end
    for key, field in pairs(value) do
        if type(key) ~= "string" then return false end
        local kind = type(field)
        if kind ~= "boolean" and kind ~= "number" and kind ~= "string" then return false end
    end
    return true
end

return M
