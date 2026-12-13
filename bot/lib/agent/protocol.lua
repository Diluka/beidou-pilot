-- 新执行模型的跨会话协议（T4.3 之后的 P1 内核最小版本）。
--
-- 调度会话和执行体会话只通过 context.shared / context.events 交换扁平标量，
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
M.REFUGE_TOPIC = "agent.profession.refuge"

-- 限时主控被原生运行时终止时已经不能执行清理；执行体自行结束，避免阻塞下次启动。
function M.bounded(run, controller)
    return {context = {}, main = function(ctx)
        local parent = ctx.tick.session_status(controller)
        if not parent or parent.status ~= "running" then return "done", "manager_ended" end
        return run(ctx)
    end}
end

-- 加点、换装、复活和补技能期间三个执行会话不互发心跳，不计入失联、等槽或移动卡住的计时。
function M.active_time(context)
    local state, now = context.state, context.tick.time
    local fact = context.shared.read(M.ALLOCATION_TOPIC)
    if not fact or fact.value ~= true then fact = context.shared.read(M.CONDITION_TOPIC) end
    if not fact or fact.value ~= true then fact = context.shared.read(M.EQUIPMENT_TOPIC) end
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

-- 普通任务只在接单时确认。狩猎用同一主题续报本拍正在处理的任务，
-- 不把只有 150ms 有效期的沿途攻击窗口延长成存活凭证。
function M.ack(env, task)
    env.publish(M.ack_topic(task.executor), {
        task_id = task.task_id, executor = task.executor, session_id = tostring(env.script_id or ""), state = "running",
        map_id = task.map_id, scene_generation = task.scene_generation, sent_at = env.real_now or env.now,
    }, M.ACK_TTL_MS)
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
