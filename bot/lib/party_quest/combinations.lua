-- 答案只认位置集合。每条路线另存按名册排列的站位，各端不依赖上次实际移动的先后顺序。
local M = {}

local function bit(spot) return 1 << (spot - 1) end

-- 固定重量的反射格雷码。先遍历含末位的半段，再反向拼接另一半；相邻集合只换一处。
-- 把真人队长当前的位置排在最后，第一段的所有组合都可以让队长留在原处。
local function generate(n, k, anchor)
    local spots, by_bit = {}, {}
    for i = 1, n do
        if i ~= anchor then spots[#spots + 1] = i end
        by_bit[bit(i)] = i
    end
    if anchor ~= 0 then spots[n] = anchor end

    local order = {}
    local function visit(i, left, reverse, mask)
        if left == 0 then
            local previous = order[#order]
            local seats = {}
            if previous then
                local added = by_bit[mask & ~previous.mask]
                for slot, spot in ipairs(previous.seats) do
                    seats[slot] = mask & bit(spot) ~= 0 and spot or added
                end
            else
                for _, spot in ipairs(spots) do
                    if mask & bit(spot) ~= 0 then seats[#seats + 1] = spot end
                end
            end
            order[#order + 1] = { mask = mask, seats = seats }
            return
        end
        if reverse then visit(i - 1, left - 1, false, mask | bit(spots[i])) end
        if i > left then visit(i - 1, left, reverse, mask) end
        if not reverse then visit(i - 1, left - 1, true, mask | bit(spots[i])) end
    end
    visit(n, k, true, 0)
    return order
end

-- 提供手排路线时保留地图专用的换位顺序与分工；缺省按格雷码生成。
function M.new(names, areas, required, route)
    local order = {}
    if route then
        for i, seats in ipairs(route) do
            local mask = 0
            for _, spot in ipairs(seats) do
                mask = mask | bit(spot)
            end
            order[i] = { mask = mask, seats = seats }
        end
    else
        order = generate(#names, required, 0)
    end
    local groups = {}
    for i, plan in ipairs(order) do
        local labels = {}
        for slot, spot in ipairs(plan.seats) do
            labels[slot] = names[spot]
        end
        -- 原生检查点将数字转为 double。用 32 位一段，九选五只占 4 个值，换队长站位不重编号。
        groups[plan.mask] = { text = table.concat(labels, "、"), word = (i - 1) // 32 + 1, bit = 1 << ((i - 1) % 32) }
    end
    return {
        names = names,
        areas = areas,
        required = required,
        groups = groups,
        order = order,
        anchored = not route and {} or nil,
    }
end

-- 队聊只传地点，不传角色分工。使用同一副本中能唯一确定关卡和组合的名称。
function M.index(boards)
    local by_name = {}
    for map, board in pairs(boards) do
        for mask, group in pairs(board.groups) do
            by_name[group.text] = { map = map, group = mask }
        end
    end
    return by_name
end

function M.tried(tried, group) return (tried[group.word] or 0) & group.bit ~= 0 end

function M.mark(tried, group) tried[group.word] = (tried[group.word] or 0) | group.bit end

-- 队长换箱时，各端可能看到不同的途经箱。不能用本端上一拍的分工判断队长是否照提示走。
-- 若某一箱的组合已经用尽，按共同的错题集还原换箱计划；队长另选时再优先配合实际位置。
function M.anchor(board, s, spot)
    if not board.anchored then return spot end
    if spot == 0 then return s.anchor or 0 end
    if not next(s.tried) then return spot end
    local available = 0
    for mask, group in pairs(board.groups) do
        if not M.tried(s.tried, group) then available = available | mask end
    end
    for i = 1, #board.names do
        if available & bit(i) == 0 then
            if available & bit(spot) == 0 then return i end
            -- 迟到的错题也会改变路线。站在原箱尚未出发和已经到达提示箱的队长，属于同一次换位。
            local plan, previous = M.choose(board, s.tried, i)
            if plan.seats[board.required] == spot or previous and previous.seats[board.required] == spot then
                return i
            end
            break
        end
    end
    return spot
end

function M.choose(board, tried, anchor)
    local order = board.order
    if board.anchored and anchor ~= 0 then
        if not board.anchored[anchor] then board.anchored[anchor] = generate(#board.names, board.required, anchor) end
        order = board.anchored[anchor]
    end
    local first, previous
    for i, plan in ipairs(order) do
        if not M.tried(tried, board.groups[plan.mask]) then
            if not first then
                first, previous = plan, order[i - 1]
            end
            if anchor == 0 or plan.mask & bit(anchor) ~= 0 then return plan end
        end
    end
    return first, previous
end

-- 队员够时队长在机关外；否则末位给队长，若他已站在组内另一处就与那位队员互换。
function M.assign(plan, crew, leader, anchor)
    local seats = plan.seats
    local targets = { [leader] = 0 }
    for slot, spot in ipairs(seats) do
        targets[crew[slot] or leader] = spot
    end
    if anchor ~= 0 then
        for _, id in ipairs(crew) do
            if targets[id] == anchor then
                targets[id], targets[leader] = targets[leader], anchor
                break
            end
        end
    end
    return targets
end

-- 矩形为 x、y、宽、高，不含右边和下边；0 表示未占机关。
function M.at(areas, player)
    local x, y = player.x, player.y
    for index, r in ipairs(areas) do
        if x >= r[1] and x < r[1] + r[3] and y >= r[2] and y < r[2] + r[4] then return index end
    end
    return 0
end

function M.occupied(board, members, players)
    local mask = 0
    for _, id in ipairs(members) do
        local player = players[id]
        if not player then return end
        local spot = M.at(board.areas, player)
        if spot ~= 0 then
            if mask & bit(spot) ~= 0 then return end
            mask = mask | bit(spot)
        end
    end
    if board.groups[mask] then return mask end
end

return M
