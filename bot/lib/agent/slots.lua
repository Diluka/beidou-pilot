-- 动作槽所有权表（P1 内核最小版本）。
--
-- 槽名沿用现有动作资源：item / move / skill / pickup / equip / auto_ap / skill_up。
-- 调度器统一调用 try_acquire：按固定顺序逐个获取，拿不齐就回滚已拿到的槽，
-- 由调度器决定等待、超时或改策略；执行体不自己抢槽。
local M = {}

local ORDER = {"item", "move", "skill", "pickup", "equip", "auto_ap", "skill_up"}
local RANK = {}
for index, slot in ipairs(ORDER) do RANK[slot] = index end

local function sorted(slots)
    local copy = {}
    for _, slot in ipairs(slots) do copy[#copy + 1] = slot end
    table.sort(copy, function(left, right)
        local left_rank, right_rank = RANK[left] or math.huge, RANK[right] or math.huge
        if left_rank ~= right_rank then return left_rank < right_rank end
        return left < right
    end)
    return copy
end

function M.new()
    return {owners = {}}
end

-- 尝试获取整组槽：逐个拿，冲突时释放本次已拿到的槽并返回失败原因。
-- 同一个 task 重复获取已属于自己的槽不报错（幂等）。
function M.try_acquire(state, task_id, slots)
    if type(state) ~= "table" or type(state.owners) ~= "table" then return false, "invalid_state" end
    if type(task_id) ~= "string" or task_id == "" then return false, "invalid_task" end
    if type(slots) ~= "table" then return false, "invalid_slots" end
    local acquired = {}
    for _, slot in ipairs(sorted(slots)) do
        local owner = state.owners[slot]
        if owner ~= nil and owner ~= task_id then
            M.release(state, task_id)
            return false, "slot_busy:" .. slot
        end
        if owner == nil then
            state.owners[slot] = task_id
            acquired[#acquired + 1] = slot
        end
    end
    return true, nil, acquired
end

function M.release(state, task_id)
    if type(state) ~= "table" or type(state.owners) ~= "table" then return end
    for slot, owner in pairs(state.owners) do
        if owner == task_id then state.owners[slot] = nil end
    end
end

function M.owner(state, slot)
    if type(state) ~= "table" or type(state.owners) ~= "table" then return nil end
    return state.owners[slot]
end

function M.holders(state)
    local holders = {}
    for slot, owner in pairs(state.owners or {}) do holders[slot] = owner end
    return holders
end

return M
