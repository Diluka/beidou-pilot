package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local policy = require("lib.lpq.climb")
local route_plan = require("lib.movement.route")
local edges = require("lib.movement.edges")
local terrain = require("lib.terrain")

-- 只给规划器局部几何，坐标按塔内最窄跳距和层高取样；不构造角色、动作槽或回执。
local function tower(floors, ropes, map)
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
    local g = assert(route_plan.build({ navigation = nav }, map, {}, policy(map)))
    assert(nav.model.jump_rise == 75 and #nav.candidates.jumpup == 0)
    return g
end

-- 一关从底层经绳顶上行两段，反向先避开绳轴再下穿。
local base = tower(
    { { -265, 265, 130 }, { -178, 179, -180 }, { 30, 265, -450 } },
    { { -117, -178, 85 }, { 164, -448, -185 } }
)
local up = assert(route_plan.plan(base, 1, 3, {}))
assert(#up == 4 and up[2].to == 2 and up[4].to == 3)
assert(up[1].kind == "rope_grab" and up[2].axis_exit == "up" and up[1].destination == -117)
assert(up[4].axis_exit == "up" and up[3].destination == 164)
local down = assert(route_plan.plan(base, 3, 1, {}))
assert(down[1].kind == "downjump" and down[#down].to == 1)
local narrow = tower({ { 31, 207, -713 }, { -171, -18, -751 } })
local launch = assert(route_plan.plan(narrow, 1, 2, {}))[1].directional_launch
assert(launch.sign == -1 and launch.launch_x + launch.window_before + 18 < 59.375)
local wings = tower({ { 69, 154, -2288 }, { -208, -32, -2289 } }, nil, 922010100)
local stack = tower({ { 49, 117, -506 }, { 78, 145, -539 }, { 106, 166, -572 } })
local steps_up = assert(route_plan.plan(stack, 1, 3, { start_x = 93, goal_x = 165 }))
assert(#steps_up == 2 and steps_up[1].kind == "jumpup" and steps_up[2].kind == "jumpup")
assert(not terrain.plan(wings, 1, 2, { speed = 125, blocked = wings.blocked }))
assert(route_plan.plan(wings, 1, 2, {})[1].side == 1)

-- 实机在 -152 撞楼梯立面，不能按开放边沿的候选一直向左走。
local short = tower({ { -152, -81, -1433 }, { -180, 177, -1399 } }, nil, 922010100)
assert(route_plan.plan(short, 1, 2, { start_x = -152, goal_x = 0 })[1].kind == "downjump")
local headroom = tower({ { -203, -27, -1793 }, { -120, -69, -1859 }, { -125, -57, -1924 } })
local vertical = assert(route_plan.plan(headroom, 1, 2, {}))[1]
route_plan.clear_column(headroom, vertical, { { x = -87, y = -1924 } })
assert(vertical.x == vertical.destination and vertical.x <= -110 and vertical.x >= -112)
route_plan.clear_column(headroom, vertical, { { x = -114, y = -1924 } })
assert(vertical.x == vertical.destination and vertical.x >= -80 and vertical.x <= -77)

-- 二关接壤台有 53px 落差；三关连续不同高度的窄踏板有 76/77px 上升。
local stairs = tower({ { -39, 46, -836 }, { -215, -39, -889 } })
assert(route_plan.plan(stairs, 1, 2, {})[1].directional_launch.sign == -1)
local lip = tower({ { 32, 208, -2123 }, { -178, 179, -2354 } }, { { 24, -2352, -2178 } })
local diagonal = assert(route_plan.plan(lip, 1, 2, {}))[1].directional_launch
assert(diagonal.sign == -1 and diagonal.launch_x > 32 and diagonal.runup_distance >= 30)
assert(math.abs(diagonal.launch_x - 125 * 0.2775 - 24) < 1)
local steps = tower({ { 34, 134, -448 }, { 34, 134, -468 }, { 34, 134, -525 }, { 55, 116, -544 }, { 55, 116, -601 } })
local route = assert(route_plan.plan(steps, 1, 5, {}))
assert(#route == 2 and route[1].to == 3 and route[2].to == 5)
assert(route[1].rise == 77 and route[2].rise == 76)

-- 第一间暗室出来的助跑窗和门重叠，起跳时不能按上；离开门区后才能抓绳。
local entrance = tower({ { 38, 98, -1365 }, { -4, 81, -1563 } }, { { 4, -1561, -1033 } }, 922010400)
entrance.portals = { { x = 69, y = -1367, type = 1 }, { x = 4, y = -1365, type = 0 } }
local grab = assert(route_plan.plan(entrance, 1, 2, { start_x = 69, goal_x = 4 }))[1]
assert(grab.kind == "rope_grab" and grab.directional_launch.sign == -1)
assert(not edges.can_grab_up(entrance, { x = grab.directional_launch.launch_x, y = -1365 }))
assert(not edges.can_grab_up(entrance, { x = 45, y = -1400 }))
assert(edges.can_grab_up(entrance, { x = 44, y = -1400 }))
assert(edges.can_grab_up(entrance, { x = 4, y = -1400 }))

-- 暗室出生侧不能从 -15 直接下穿到 165；出口侧要下绳，不能封掉同平台对的绳路。
for map = 922010401, 922010405 do
    local dark = tower({
        { 57, 147, -15 },
        { -33, 57, 45 },
        { -123, -33, 105 },
        { -303, 393, 165 },
        { -1473, -1227, -75 },
        { -1473, -1113, 285 },
    }, { { -1306, -73, 213 } }, map)
    local descent = assert(route_plan.plan(dark, 1, 4, { start_x = 111, goal_x = 335 }))
    assert(#descent == 3)
    for _, edge in ipairs(descent) do
        assert(edge.kind == "drop")
    end
    local rope = assert(route_plan.plan(dark, 5, 6, { start_x = -1366, goal_x = -1306 }))
    assert(rope[1].kind == "rope_grab" and rope[1].rise > 0 and rope[2].axis_exit == "down")
    assert(route_plan.plan(dark, 6, 5, {})[1].kind == "rope_grab")
end

-- 五关中段向两侧跳，离绳高度要给横移留足下落时间；从离绳太远的箱台向中央走落。
local room = tower(
    { { -265, 265, -221 }, { -178, 179, -2490 }, { 158, 265, -1414 }, { -265, -155, -1458 }, { 169, 265, -2014 } },
    { { -8, -2488, -286 } },
    922010502
)
for i = 3, 4 do
    local hop = assert(route_plan.plan(room, 1, i, {}))
    assert(hop[1].kind == "rope_grab" and hop[2].kind == "rope_climb" and hop[3].kind == "rope_leave")
    assert(hop[3].to == i and hop[3].side_exit and hop[2].target_y > -2488)
    assert((hop[3].rise - 93) / 670 * 162.5 + 77 >= math.abs(hop[3].destination - hop[1].destination))
    local back = assert(route_plan.plan(room, i, 1, {}))[1]
    assert(back.kind == "walkoff" and back.side == (i == 3 and -1 or 1))
end
assert(route_plan.plan(room, 1, 5, {})[2].to == 2)
assert(route_plan.plan(room, 2, 5, {})[1].side == 1)
local mage = tower({ { -177, 180, -3378 }, { -176, 181, -2461 } }, { { 15, -3376, -2500 } }, 922010501)
local descend = assert(route_plan.plan(mage, 1, 2, {}))
assert(descend[1].kind == "rope_grab" and descend[1].rise > 0 and descend[2].axis_exit == "down")
local archer = tower({ { -265, -183, -1469 }, { -265, -183, -1263 } }, { { -227, -1467, -1292 } })
local column = assert(route_plan.plan(archer, 1, 2, {}))[1]
assert(column.kind == "downjump" and math.abs(column.x + 227) > 14)
print("时空裂缝：绳顶与中段、窄缝助跑、回落、交错踏板和避绳下穿通过")
