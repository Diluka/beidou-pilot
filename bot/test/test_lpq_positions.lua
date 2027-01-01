package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local route = require("lib.lpq.positions").route
local areas = require("lib.lpq.board").areas
local at = require("lib.party_quest.combinations").at

-- 两次折返都要能从普通跳跃的落点和跳高改变后的中间踏板继续。
for _, base in ipairs({ 454, 230 }) do
    for _, drop in ipairs({ 0, 33, 55, 77, 99, 112, 145, 167, 189 }) do
        local x, action = route(base - drop, 1)
        assert(action == "jump" and (drop < 99 and x > 0 or drop >= 99 and x < 0))
    end
    local x, action = route(base - 211, 1)
    assert(action == "walk" and x > 0)
end
for _, y in ipairs({ 6, -27, -49, -71 }) do
    local x, action = route(y, 1)
    assert(action == "jump" and x > 0)
end

-- 横走时可以掉层，跳高增强也可能越层。从每个实际接地高度重算，不沿用之前的箱号。
for goal = 1, 9 do
    for _, y in ipairs({ -106, -145, -184, -223 }) do
        local x, action = route(y, goal)
        local area = areas[goal]
        if y < area[2] then
            assert(action == "down")
        elseif y >= area[2] + area[4] then
            assert(action == "jump")
        else
            assert(action == "stand")
        end
        for _, dx in ipairs({ -8, 8 }) do
            assert(at(areas, { x = x + dx, y = area[2] + 10 }) == goal)
        end
    end
end

local function check(y, goal, target, action)
    local x, next_action = route(y, goal)
    assert(x == target and next_action == action)
end
check(-204, "npc", 159, "stand")
check(-138, "gate", 49, "up")
check(-391, "gate", -120, "stand")
assert(not route(-391, 1))
print("玩具城九箱：折返踏板、各层换位、蓝气球和梯顶出口通过")
