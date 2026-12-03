-- 邮箱回执出口（T4.3 R2）：主控命令应用结果与 Intake 拒绝结果统一写入同一个
-- outbox，由 io.publish 落盘到 mailbox queue。回执不再由调用方直接改
-- state.pending_receipts；后续动作代理/仲裁结果也通过这里收口。
local M = {}

local KEY = "receipt_outbox"

local function queue_of(context, create)
    local state = type(context) == "table" and context.state
    if type(state) ~= "table" then return nil end
    local queue = state[KEY]
    if type(queue) ~= "table" and create then
        queue = {}
        state[KEY] = queue
    end
    return queue
end

function M.offer(context, receipt)
    if type(receipt) ~= "table" then return false end
    local queue = queue_of(context, true)
    if not queue then return false end
    queue[#queue + 1] = receipt
    context.state.force_publish = true
    return true
end

function M.pending(context)
    local queue = queue_of(context, false)
    if type(queue) ~= "table" then return {} end
    local copy = {}
    for index, receipt in ipairs(queue) do copy[index] = receipt end
    return copy
end

-- 取出全部待落盘回执由 io.publish 逐条写入；写失败的由调用方放回 outbox。
function M.drain(context)
    local queue = queue_of(context, false)
    if type(queue) ~= "table" or #queue == 0 then return {} end
    context.state[KEY] = {}
    local drained = {}
    for index, receipt in ipairs(queue) do drained[index] = receipt end
    return drained
end

function M.restore(context, receipts)
    if type(receipts) ~= "table" or #receipts == 0 then return end
    local queue = queue_of(context, true)
    if not queue then return end
    for _, receipt in ipairs(receipts) do queue[#queue + 1] = receipt end
    context.state.force_publish = true
end

return M
