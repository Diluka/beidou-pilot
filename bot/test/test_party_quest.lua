-- 纯组合算法与进度格式。用互不相交的合成区域，不依赖游戏地图或客户端。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local combinations = require("lib.party_quest.combinations")
local progress = require("lib.party_quest.progress")

local names, areas, points = {}, {}, { [0] = { x = 0, y = 0 } }
for i = 1, 9 do
    names[i], areas[i], points[i] = i .. "号箱", { i * 10, 0, 6, 4 }, { x = i * 10 + 3, y = 2 }
end
local board = combinations.new(names, areas, 5)
local by_name = combinations.index({ [101] = board })
local leader = 23
local five, six = { 7, 11, 17, 19, 23 }, { 7, 11, 17, 19, 23, 31 }
local four_crew, five_crew = { 7, 11, 17, 19 }, { 7, 11, 17, 19, 31 }

-- 按成员的实际位置独立验证组合、换位人数、判错去重及队聊标识，不能用生成顺序充当预期答案。
local function exhaust(members, crew, initial)
    local state, seen, last = { tried = {} }, {}, nil
    for i = 1, 126 do
        local anchor = initial == 0 and 0 or combinations.anchor(board, state, last and last[leader] or initial)
        local plan = assert(combinations.choose(board, state.tried, anchor))
        local targets = combinations.assign(plan, crew, leader, anchor)
        state.anchor, state.targets = anchor, targets
        local moved, places, players = 0, {}, {}
        for _, id in ipairs(members) do
            local spot = targets[id]
            players[id] = assert(points[spot])
            if spot ~= 0 then places[#places + 1] = spot end
            if last and last[id] ~= spot then moved = moved + 1 end
        end
        assert(not last or moved == 1)
        if members == six then assert(targets[leader] == 0) end
        if initial ~= 0 then
            assert((targets[leader] == initial) == (i <= 70))
            -- 队长可能仍在上一个箱子，跳出判定区后才落在提示位置。全程不应重新分配。
            if last then assert(combinations.anchor(board, state, last[leader]) == anchor) end
            assert(combinations.anchor(board, state, 0) == anchor)
            state.anchor = combinations.anchor(board, state, targets[leader])
            local current = combinations.choose(board, state.tried, state.anchor)
            assert(table.concat(current.seats) == table.concat(plan.seats))
        end
        last = targets
        table.sort(places)
        assert(#places == 5)
        for j = 2, 5 do
            assert(places[j] > places[j - 1])
        end
        local key = table.concat(places, ",")
        assert(not seen[key])
        seen[key] = true
        players[7], players[11] = players[11], players[7]
        local actual = combinations.occupied(board, members, players)
        assert(actual == plan.mask)
        local group = board.groups[actual]
        assert(by_name[group.text].group == actual and by_name[group.text].map == 101)
        combinations.mark(state.tried, group)
        combinations.mark(state.tried, group)
        if i == 125 then
            state.wrong, state.unreported = i, actual
            local saved = progress.capture(state)
            local words, count = {}, 0
            for word, value in pairs(saved.tried) do
                count = count + 1
                words[("%f"):format(word)] = value + 0.0
            end
            assert(count == 4, "126 个组合的记录必须放进原生回调的值预算")
            saved.tried = words
            state = progress.restore(saved)
            assert(state.wrong == 125 and state.unreported == actual)
        end
    end
    assert(not combinations.choose(board, state.tried, initial))
    assert(not combinations.choose(board, state.tried, 0), "改变队长位置不能清除旧记录")
end

exhaust(six, five_crew, 0)
for anchor = 0, 9 do
    exhaust(five, four_crew, anchor)
end

-- 真人没有照提示去九号箱，选择五号箱时重新按实际站位配合。
local state = { anchor = 9, tried = {} }
local anchor = combinations.anchor(board, state, 5)
assert(anchor == 5)
assert(combinations.assign(combinations.choose(board, {}, anchor), four_crew, leader, anchor)[leader] == 5)

-- 九号箱的 70 组试完后，途经八号箱的观察只有部分队员收到。到达四号箱后必须重新一致。
local function route_after(steps, delayed)
    local s = { anchor = 9, tried = {} }
    for i = 1, delayed and 69 or 70 do
        combinations.mark(s.tried, board.groups[board.order[i].mask])
    end
    for _, spot in ipairs(steps) do
        s.anchor = combinations.anchor(board, s, spot)
    end
    if delayed then
        combinations.mark(s.tried, board.groups[board.order[70].mask])
        s.anchor = combinations.anchor(board, s, 4)
    end
    return table.concat(combinations.choose(board, s.tried, s.anchor).seats)
end
assert(route_after({ 9, 0, 4 }) == "23184")
assert(route_after({ 9, 8, 0, 4 }) == "23184")
assert(route_after({ 9, 0, 4 }, true) == "23184")

-- 五人挤四箱、六人进五箱、队员缺读都不能排除答案。
local players = { [7] = points[1], [11] = points[2], [17] = points[3], [19] = points[4], [23] = points[4] }
assert(not combinations.occupied(board, five, players))
players[31] = points[9]
assert(not combinations.occupied(board, six, players))
players[23] = nil
assert(not combinations.occupied(board, six, players))
players[23] = points[0]
assert(combinations.occupied(board, six, players))
print("多人机关：九选五全覆盖、单人换位、队长留位、实际占位与末组续接通过")
