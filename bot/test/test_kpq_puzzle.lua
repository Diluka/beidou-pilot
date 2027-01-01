package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local boards = require("lib.kpq.boards")
local combinations = require("lib.party_quest.combinations")
local parse = require("lib.kpq.protocol").parse

local function at(map, player) return combinations.at(boards[map].areas, player) end

-- 机关矩形不含右、下边缘；实测落点覆盖全部三关。
local points = {
    [103000801] = { { -753, -25 }, { -719, -264 }, { -584, -255 }, { -481, 25 } },
    [103000802] = { { 678, -135 }, { 861, -75 }, { 1028, -135 }, { 949, -195 }, { 772, -195 } },
    [103000803] = { { 927, -234 }, { 894, -182 }, { 963, -182 }, { 862, -130 }, { 927, -130 }, { 998, -130 } },
}
assert(at(103000802, { x = 861, y = -72 }) == 0)
assert(at(103000801, { x = -751, y = -25 }) == 0)
assert(at(103000803, { x = 910, y = -236 }) == 1)
assert(at(103000803, { x = 927, y = -127 }) == 0)

-- 换人不算新组合。每组三个位置均应有效，且队聊能无歧义地还原关卡和分工。
for map, row in pairs(points) do
    for i, point in ipairs(row) do
        assert(at(map, { x = point[1], y = point[2] }) == i)
    end
    local seen, n = {}, #row
    local route = boards[map].order
    assert(#route == n * (n - 1) * (n - 2) // 6)
    for i, plan in ipairs(route) do
        local places = { table.unpack(plan.seats) }
        table.sort(places)
        assert(places[1] >= 1 and places[1] < places[2] and places[2] < places[3] and places[3] <= n)
        local key = table.concat(places)
        assert(not seen[key])
        seen[key] = true
        local text = ("废都第%d次检查，%s不对，换一组。"):format(i, boards[map].groups[plan.mask].text)
        local signal = assert(parse(text))
        assert(signal.kind == "wrong" and signal.map == map and signal.group == plan.mask and signal.number == i)
    end
end
print("废都机关：判定边界、组合完备性与队聊往返通过")
