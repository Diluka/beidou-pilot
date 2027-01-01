package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local numbers = require("lib.lpq.numbers")

-- 从 st00 经中央重叠的四组踏板到最上方，右走落在第一排箱下。
for _, y in ipairs({ -219, -239, -296, -316, -373, -393, -450, -470 }) do
    local x, action = numbers.route(y)
    assert(action == "jump" and x - 8 >= -47 and x + 8 <= 14)
end
local right, walk = numbers.route(-527)
assert(walk == "walk" and right > 18)
assert(not numbers.route(182))

-- 原图每排三个入口的横坐标、第一箱脚点和箱下基座。除正确入口外都指回 st00。
local portals = {
    { 48, 138, 232, -555, -516 },
    { -225, -137, -49, -722, -684 },
    { 61, 156, 244, -913, -874 },
    { -232, -142, -50, -1090, -1051 },
    { 49, 144, 234, -1267, -1228 },
    { -222, -136, -44, -1437, -1398 },
    { 45, 132, 221, -1601, -1562 },
    { -235, -144, -51, -1769, -1730 },
    { 52, 138, 228, -1934, -1895 },
    { -224, -136, -46, -2127, -2089 },
    { 49, 135, 231, -2304, -2265 },
    { -232, -145, -56, -2476, -2437 },
    { 50, 137, 233, -2657, -2618 },
    { -231, -144, -56, -2822, -2783 },
    { 50, 139, 234, -2992, -2953 },
}
local answer = "331221112132113"
for i, row in ipairs(portals) do
    local goal = row[tonumber(answer:sub(i, i))]
    local x, action, index = numbers.route(row[4], true, false)
    assert(x == goal and action == "press" and index == i)
    local base_x, climb = numbers.route(row[5])
    assert(base_x == goal and climb == "jump")
    assert(select(2, numbers.route(row[4], false, true)) == "wait")
    assert(not numbers.landed(i, goal, row[4])) -- 未动
    assert(not numbers.landed(i, 103, -219)) -- 回起点
    local target = portals[i + 1] or { -1, [4] = -3162 }
    assert(numbers.landed(i, target[1], target[4]))
    assert(not numbers.landed(i, nil, target[4]))
    assert(not numbers.landed(i, target[1], target[5])) -- 落入箱缝
    if target[2] then assert(not numbers.landed(i, target[2], target[4])) end
end

-- h044 只送到 next00；同图门间隔和跨图排队都满足才可以再次按上。
local x, action, exit = numbers.route(-3162, true, false)
assert(x == -1 and action == "queue")
assert(select(2, numbers.route(-3162, false, true)) == "wait")
assert(select(2, numbers.route(-3162, false, false)) == "press")
assert(not numbers.landed(exit, -1, -3162))
print("时空裂缝第六关：入口踏板、十五排数字箱与传送落点、终点排队通过")
