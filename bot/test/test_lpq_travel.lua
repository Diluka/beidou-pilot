package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local climb = require("lib.lpq.climb")
local terrain = require("lib.terrain")

-- 只给规划器局部几何，坐标按塔内最窄跳距和层高取样；不构造角色、动作槽或回执。
local function tower(floors, ropes)
    local nav = {
        model = {
            stand_height = 70,
            wall_margin = 12,
            min_platform_width = 16,
            jump_rise = 75,
            drop_min = 4,
            drop_max = 65,
            rope_grab = 76,
        },
        platforms = {},
        ropes = {},
        walls = {},
        terrain_left = -265,
        terrain_right = 265,
        candidates = { walk = {}, step = {}, jumpup = {}, drop = {}, rope = {} },
    }
    for i, f in ipairs(floors) do
        local l, r, y = table.unpack(f)
        nav.platforms[i] =
            { index = i, left = l, right = r, open_left = l > -265, open_right = r < 265, segments = { l, r, y, y } }
    end
    for i, r in ipairs(ropes or {}) do
        nav.ropes[i] = { index = i, x = r[1], y1 = r[2], y2 = r[3], platforms = {} }
    end
    local g = assert(climb.build(nav, {}))
    assert(nav.model.jump_rise == 75 and #nav.candidates.jumpup == 0)
    return g
end

-- 一关从底层经绳顶上行两段，反向先避开绳轴再下穿。
local base = tower(
    { { -265, 265, 130 }, { -178, 179, -180 }, { 30, 265, -450 } },
    { { -117, -178, 85 }, { 164, -448, -185 } }
)
local up = assert(climb.plan(base, 922010100, 1, 3))
assert(#up == 2 and up[1].to == 2 and up[2].to == 3)
assert(up[1].kind == "rope_grab" and up[1].floor == -180 and up[1].destination == -117)
assert(up[2].floor == -450 and up[2].destination == 164)
local down = assert(climb.plan(base, 922010100, 3, 1))
assert(down[1].kind == "downjump" and down[#down].to == 1)
local narrow = tower({ { 31, 207, -713 }, { -171, -18, -751 } })
local launch = assert(climb.plan(narrow, 922010100, 1, 2))[1].directional_launch
assert(launch.sign == -1 and launch.launch_x + launch.window_before + 18 < 59.375)
local wings = tower({ { 69, 154, -2288 }, { -208, -32, -2289 } })
local stack = tower({ { 49, 117, -506 }, { 78, 145, -539 }, { 106, 166, -572 } })
local steps_up = assert(climb.plan(stack, 922010100, 1, 3, 93, 165))
assert(#steps_up == 2 and steps_up[1].kind == "jumpup" and steps_up[2].kind == "jumpup")
assert(not terrain.plan(wings, 1, 2, { speed = 125, blocked = wings.blocked }))
assert(climb.plan(wings, 922010100, 1, 2)[1].side == 1)

-- 二关接壤台有 53px 落差；三关连续不同高度的窄踏板有 76/77px 上升。
local stairs = tower({ { -39, 46, -836 }, { -215, -39, -889 } })
assert(climb.plan(stairs, 922010200, 1, 2)[1].directional_launch.sign == -1)
local lip = tower({ { 32, 208, -2123 }, { -178, 179, -2354 } }, { { 24, -2352, -2178 } })
local diagonal = assert(climb.plan(lip, 922010200, 1, 2))[1].directional_launch
assert(diagonal.sign == -1 and diagonal.launch_x > 32 and diagonal.runup_distance >= 30)
assert(math.abs(diagonal.launch_x - 125 * 0.2775 - 24) < 1)
local steps = tower({ { 34, 134, -448 }, { 34, 134, -468 }, { 34, 134, -525 }, { 55, 116, -544 }, { 55, 116, -601 } })
local route = assert(climb.plan(steps, 922010300, 1, 5))
assert(#route == 2 and route[1].to == 3 and route[2].to == 5)
assert(route[1].rise == 77 and route[2].rise == 76)

-- 五关中段向两侧跳，离绳高度要给横移留足下落时间；从离绳太远的箱台向中央走落。
local room = tower(
    { { -265, 265, -221 }, { -178, 179, -2490 }, { 158, 265, -1414 }, { -265, -155, -1458 }, { 169, 265, -2014 } },
    { { -8, -2488, -286 } }
)
for i = 3, 4 do
    local hop = assert(climb.plan(room, 922010502, 1, i))[1]
    assert(hop.kind == "rope_grab" and hop.to == i and hop.exit < hop.floor and hop.exit > -2488)
    assert((hop.floor - hop.exit - 93) / 670 * 162.5 + 77 >= math.abs(hop.aim - hop.destination))
    local back = assert(climb.plan(room, 922010502, i, 1))[1]
    assert(back.kind == "walkoff" and back.side == (i == 3 and -1 or 1))
end
assert(climb.plan(room, 922010503, 1, 5)[1].to == 2)
assert(climb.plan(room, 922010503, 2, 5)[1].side == 1)
local mage = tower({ { -177, 180, -3378 }, { -176, 181, -2461 } }, { { 15, -3376, -2500 } })
local descend = assert(climb.plan(mage, 922010501, 1, 2))[1]
assert(descend.kind == "rope_grab" and descend.rise > 0 and descend.floor == -2461)
local archer = tower({ { -265, -183, -1469 }, { -265, -183, -1263 } }, { { -227, -1467, -1292 } })
local column = assert(climb.plan(archer, 922010700, 1, 2))[1]
assert(column.kind == "downjump" and math.abs(column.x + 227) > 14)
print("时空裂缝：绳顶与中段、窄缝助跑、回落、交错踏板和避绳下穿通过")
