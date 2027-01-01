-- 各执行域只维护自己的目标。排队不占动作槽，不缓存现场或可执行的输入。
local M = { URGENT = 10, NORMAL = 100, BACKGROUND = 200 }

function M.new() return { goals = {}, goal_order = {} } end

function M.insert(pool, goal)
    local order = pool.goal_order
    local index = #order + 1
    while index > 1 and pool.goals[order[index - 1]].priority > goal.priority do
        index = index - 1
    end
    pool.goals[goal.id] = goal
    table.insert(order, index, goal.id)
end

function M.remove(pool, id)
    if not pool.goals[id] then return end
    pool.goals[id] = nil
    for i, key in ipairs(pool.goal_order) do
        if key == id then return table.remove(pool.goal_order, i) end
    end
end

-- 同一需求每拍只更新就绪条件。同级保持首次入队次序；改变优先级才重新排队。
function M.offer(pool, id, priority, blocked, blocked_by)
    local goal = pool.goals[id]
    if not goal or goal.priority ~= priority then
        if goal then M.remove(pool, id) end
        goal = { id = id, priority = priority }
        M.insert(pool, goal)
    end
    goal.blocked, goal.blocked_by = blocked, blocked_by
    return goal
end

function M.update(pool, id, needed, priority, blocked, blocked_by)
    if needed then return M.offer(pool, id, priority, blocked, blocked_by) end
    M.remove(pool, id)
end

-- 前置目标即使自己也在等待，依然阻塞依赖者。现场条件和依赖分别检查，不能用优先级代替。
function M.blocker(pool, goal)
    local id = goal.blocked_by
    if id and pool.goals[id] then return id end
end

-- 同一独占窗口一次只借给一个就绪目标。跨槽并行由调度器按相同顺序逐组申请。
function M.first(pool, owner)
    for _, id in ipairs(pool.goal_order) do
        local goal = pool.goals[id]
        if
            (not owner or owner == goal.owner)
            and not goal.running
            and not goal.blocked
            and not M.blocker(pool, goal)
        then
            return goal
        end
    end
end

-- 输出只含可解释的生命周期，不把背包实例、玩家名、输入或窗口句柄带进状态报告。
function M.snapshot(pool)
    local rows = {}
    for _, id in ipairs(pool.goal_order) do
        local goal = pool.goals[id]
        local dependency = M.blocker(pool, goal)
        local phase = goal.running and "running" or (dependency or goal.blocked) and "blocked" or "queued"
        local request = goal.request
        rows[#rows + 1] = {
            id = id,
            priority = goal.priority,
            state = phase,
            blocked_by = dependency,
            reason = type(goal.blocked) == "string" and goal.blocked or nil,
            kind = goal.kind or request and request.kind,
            map_id = request and request.map_id,
            request_id = request and (request.intent_id or request.command_id or request.request_id),
        }
    end
    return rows
end

return M
