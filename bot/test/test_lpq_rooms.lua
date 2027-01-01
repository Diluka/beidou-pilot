package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local rooms = require("lib.lpq.rooms")
local special = require("lib.lpq.special")

-- 五人真人队长只余四端托管，六人全托管则每人正好一间；物理担当可兼隐身。
for _, workers in ipairs({ { 7, 9, 2, 5 }, { 7, 9, 2, 5, 4 }, { 7, 9, 2, 5, 4, 3 } }) do
    for _, mage in ipairs(workers) do
        for _, thief in ipairs(workers) do
            if mage ~= thief then
                local roles = { mage = mage, thief = thief, physical = thief }
                local assigned = {}
                for _, actor in ipairs(workers) do
                    for level = 4, 5 do
                        local route = assert(rooms.plan(level, workers, roles, actor))
                        if level == 5 then assert(#route >= 1 and #route <= 2) end
                        for _, room in ipairs(route) do
                            assert(room // 100 == level and not assigned[room])
                            assigned[room] = actor
                        end
                    end
                end
                for i = 401, 403 do
                    assert(assigned[i] == mage)
                end
                assert(assigned[404] == thief and assigned[405] == thief)
                assert(assigned[501] == mage and assigned[506] == thief)
                for i = 502, 505 do
                    assert(assigned[i] and assigned[i] ~= mage and assigned[i] ~= thief)
                end
            end
        end
    end
end
local team = { 4, 8, 1, 3 }
assert(not rooms.plan(4, team, { mage = 4 }, 4))
assert(not rooms.plan(4, team, { physical = 8 }, 4))
assert(not rooms.plan(5, team, { mage = 4 }, 4))
assert(not rooms.plan(5, team, { thief = 8 }, 4))

-- 上一间的存量不算，不能据最后一只怪或箱子消失过关。
for room, need in pairs({ [401] = 1, [404] = 2, [405] = 1, [502] = 4, [506] = 4 }) do
    for n = 0, need do
        local count, complete = rooms.progress(room, 4, 4 + n)
        assert(count == n and complete == (n == need))
    end
end
assert(not rooms.progress(504, nil, 4))
assert(not rooms.progress(504, 4, 3))

-- buff 缓存不可用与确认没有隐身是两种不同情况；移速效果不证明隐身。
local stealth = { stat = "DARKSIGHT", remaining_ms = 30500 }
local speed = { stat = "SPEED", buff_id = 4001003, remaining_ms = 80000 }
assert(not special.remaining({ buffs_status = "unavailable", buffs = { stealth } }))
assert(special.remaining({ buffs_status = "ok", buffs = { speed } }) == 0)
assert(special.remaining({ buffs_status = "ok", buffs = { speed, stealth } }) == 30500)
stealth.remaining_ms = 0
assert(not special.remaining({ buffs_status = "ok", buffs = { stealth } }))
assert(special.cover(nil, 25000) == "wait")
assert(special.cover(0, 25000) == "cast")
assert(special.cover(14000, 25000) == "wait")
assert(not special.cover(14000, 25000, false, 1))
assert(special.cover(29000, 25000, false, 1) == "move")
assert(special.cover(14000, 25000, true) == "move")
assert(not special.cover(0, 25000, true))

-- 502 上方一对箱子高差只有 4，但隔着整条竖井；工具只能返回当前位置对应的活箱。
local left = { template_id = 2202003, state = 0, x = -204, y = -3013 }
local right = { template_id = 2202003, state = 3, x = 221, y = -3009 }
assert(rooms.crate(502, 3, { left, right }) == right)
assert(rooms.crate(502, 4, { right, left }) == left)
right.state = 4
assert(not rooms.crate(502, 3, { left, right }))
right.state, right.template_id = 0, 2202002
assert(not rooms.crate(502, 3, { right }))
assert(not rooms.crate(506, 1, nil))
local step = { template_id = 2202003, state = 1, x = 148, y = -1299 }
assert(rooms.crate(504, 1, { step }) == step)
assert(not rooms.crate(505, 1, { step }))

-- 501 每次按本层算下一次位移。第一段长绳中间不能直接施法，密集台阶每隔一层才有箱子。
local function blink(y, goal, start, dest)
    local x, a, b = special.blink_route(y, goal)
    assert(a == start and b == dest and math.abs(b - a) <= 150 and x >= -175 and x <= 175)
end
blink(-215, -1291, -1176, -1291)
blink(-3510, -3378, -3510, -3378)
for _, y in ipairs({ -3378, -3000, -2461 }) do
    blink(y, -2350, -2461, -2350)
end
blink(-2350, -2132, -2350, -2241)
blink(-2241, -2132, -2241, -2132)
blink(-2132, -1914, -2132, -2023)
blink(-2023, -1914, -2023, -1914)
blink(-1914, -1805, -1914, -1805)
assert(not special.blink_route(-1805, -1914))
print("时空裂缝：暗室分工、五六人轮转、箱子匹配与瞬移平台通过")
