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
local function exhaust(members, crew, anchor)
    local tried, seen, last = {}, {}, nil
    for i = 1, 126 do
        local plan = assert(combinations.choose(board, tried, anchor))
        local targets = combinations.assign(plan, crew, leader, anchor)
        local moved, places, players = 0, {}, {}
        for _, id in ipairs(members) do
            local spot = targets[id]
            players[id] = assert(points[spot])
            if spot ~= 0 then places[#places + 1] = spot end
            if last and last[id] ~= spot then moved = moved + 1 end
        end
        assert(not last or moved == 1)
        if members == six then assert(targets[leader] == 0) end
        if anchor ~= 0 then assert((targets[leader] == anchor) == (i <= 70)) end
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
        combinations.mark(tried, group)
        combinations.mark(tried, group)
        if i == 125 then
            local saved = progress.capture({ tried = tried, targets = targets, wrong = i, unreported = actual })
            local words, count = {}, 0
            for word, value in pairs(saved.tried) do
                count = count + 1
                words[("%f"):format(word)] = value + 0.0
            end
            assert(count == 4, "126 个组合的记录必须放进原生回调的值预算")
            saved.tried = words
            local restored = progress.restore(saved)
            assert(restored.wrong == 125 and restored.unreported == actual)
            tried = restored.tried
        end
    end
    assert(not combinations.choose(board, tried, anchor))
    assert(not combinations.choose(board, tried, 0), "改变队长位置不能清除旧记录")
end

exhaust(six, five_crew, 0)
for anchor = 0, 9 do
    exhaust(five, four_crew, anchor)
end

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
