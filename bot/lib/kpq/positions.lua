-- 0 到克鲁特，1..6 按机关判定顺序站位，9 到已开启的门。只控制本人。
local jump = require("lib.movement.jump")
local terrain = require("lib.terrain")
local M = {}

-- 9020001 逐人计数，矩形右边和下边不含端点。木桶只认桶面上下 2 像素。
local areas = {
    [103000801] = { { -755, -132, 4, 218 }, { -721, -340, 4, 166 }, { -586, -326, 4, 150 }, { -483, -181, 4, 222 } },
    [103000802] = {
        { 608, -180, 140, 50 },
        { 791, -117, 140, 45 },
        { 958, -180, 140, 50 },
        { 876, -238, 140, 45 },
        { 702, -238, 140, 45 },
    },
    [103000803] = {
        { 910, -236, 35, 5 },
        { 877, -184, 35, 5 },
        { 946, -184, 35, 5 },
        { 845, -132, 35, 5 },
        { 910, -132, 35, 5 },
        { 981, -132, 35, 5 },
    },
}

function M.at(map, player)
    local x, y = player.x, player.y
    for index, r in ipairs(areas[map]) do
        if x >= r[1] and x < r[1] + r[3] and y >= r[2] and y < r[2] + r[4] then return index end
    end
    return 0
end

local xs, ys = { -753, -719, -584, -481 }, { -25, -264, -255, 25 }
local platforms = { 678, 861, 1028, 946, 772 }
local barrels = { 927, 894, 963, 862, 927, 998 }

local function rope(c, p, s, t, goal)
    p.move(nil)
    p.jump(false)
    local x, y = c.x, c.y
    -- 左下、左上、右上、右下。上层先爬同侧下绳到中层平台，挂绳时可能没有速度。
    local lower = goal == 2 and 1 or goal == 3 and 4 or goal
    if c.on_rope then
        s.grab = nil
        if x == xs[goal] then
            if math.abs(y - ys[goal]) <= 9 then return true end
            p.move(y > ys[goal] and "up" or "down")
        elseif x == xs[lower] then
            p.move("up")
        else
            p.move("down")
        end
        return
    end
    if not c.on_ground then
        if s.grab then p.move("up") end
        return
    end
    if s.grab and t - s.grab < 0.45 then
        p.move("up")
        return
    end
    s.grab = nil
    local dest
    if y > 50 then
        dest = xs[lower] or (goal == 0 and -348 or -218)
    elseif y < -290 then
        dest = xs[goal == 2 and 2 or 3]
    elseif x > -400 then
        p.move("right")
        return
    elseif (goal == 2 and x <= -672) or (goal == 3 and x >= -639) then
        dest = xs[goal]
    else
        -- 两座中层平台间有缺口，换侧或去门时先回底层。
        p.move(x < -655 and "right" or "left")
        return
    end
    local v = c.physics and c.physics.velocity
    if not v then return end
    local dx, vx = dest - x, v.x
    local floorGoal = y > 50 and (goal == 0 or goal == 9)
    if math.abs(dx) > (floorGoal and 13 or 6) then
        if math.abs(dx) >= 14 or dx * vx <= 0 or math.abs(vx) <= 15 then p.move(dx > 0 and "right" or "left") end
    elseif math.abs(vx) <= 4 then
        if floorGoal then return true end
        if y < -290 then
            p.move("down")
        else
            s.grab = t
            p.move("up")
            p.jump()
        end
    end
end

local function stand(ctx, s, t, goal, third)
    local c, p = ctx.game.character, ctx.game.player
    local function trace(event, aim)
        local pose = c.physics
        if not pose.update_id then return end
        local fmt = "废都跳跃 %s goal=%d aim=%g update=%d x=%.1f y=%.1f vx=%.1f vy=%.1f fh=%s display=%g,%g"
        ctx.game.log(
            fmt:format(
                event,
                goal,
                aim,
                pose.update_id,
                pose.x,
                pose.y,
                pose.velocity.x,
                pose.velocity.y,
                pose.support_foothold_id,
                c.x,
                c.y
            )
        )
    end
    -- 精确站位不能靠显示坐标判断是否踩中机关。
    s.precise = true
    local u, _, landed = jump.observe(s, c, p, t, trace)
    if not u then return end
    local x, y = u.x, math.floor(u.y + 0.5)
    if landed then s.miss = math.floor(landed.y + 0.5) == y and landed or nil end
    local function move(side) jump.move(p, side) end
    local function align(dest, margin) return jump.align(p, u, dest, margin) end
    local function leap(side) jump.launch(s, u, p, t, side, x, "coast") end
    local function vertical(dest)
        local miss = s.miss and s.miss.aim == dest and s.miss
        if align(jump.origin(dest, dest, 8, miss)) then jump.launch(s, u, p, t, 0, dest, "vertical") end
    end
    local function stair(edge, side)
        local miss = s.miss and s.miss.aim == edge and s.miss
        local motion = c.movement or {}
        local lead = terrain.stair_lead(motion.max_speed or 125, motion.max_jump_height or 77.00625, 60)
        jump.stair(s, u, p, t, edge, side, lead, miss)
    end
    local exit = goal == 0 or goal == 9
    if exit and x >= (third and 1170 or 1115) and y <= -75 then
        if goal == 0 then
            if y == -75 then return align(third and 1186 or 1147, 10) end
            move(-1)
        elseif y == -121 then
            return align(1331, 8)
        elseif third or y == -75 then
            vertical(1331)
        else
            move(0)
        end
        return
    end
    if third then
        -- 1 / 3 左右中台，2 中下，4 / 5 右左上台，含装饰踏板。
        local k
        if y <= -193 then
            k = x < 855 and 5 or 4
        elseif y <= -130 then
            k = x < 855 and 1 or 3
        elseif y <= -73 and x >= 777 and x <= 933 then
            k = 2
        end
        if exit then
            move(1)
            return
        end
        if k == goal then return align(platforms[k], 16) end
        if k == 5 or k == 4 then
            if goal == 4 or goal == 5 then
                local side = k == 5 and 1 or -1
                if (855 - x) * side > 26 then
                    move(side)
                else
                    leap(side)
                end
            else
                move(goal == 1 and -1 or goal == 3 and 1 or k == 5 and 1 or -1)
            end
        elseif k == 1 or k == 3 then
            if goal == 4 or goal == 5 then
                vertical(k == 1 and 722 or 990)
            else
                move(k == 1 and 1 or -1)
            end
        elseif k == 2 then
            local side = (goal == 1 or goal == 5) and -1 or 1
            if (855 - x) * side > -64 then
                move(side)
            else
                leap(side)
            end
        elseif y == -15 and x >= 957 and x <= 1023 then
            if x > 972 then
                move(-1)
            else
                leap(-1)
            end
        elseif y == 45 and x >= 540 then
            vertical(976)
        elseif x > 990 then
            move(-1)
        else
            move(1)
        end
        return
    end
    -- st00 下层先右行，越两级后原地跳上折返层；向左逐级到最上层入口。
    if y == 525 then
        stair(687, 1)
    elseif y == 465 then
        stair(957, 1)
    elseif y == 405 then
        stair(1227, 1)
    elseif y == 345 then
        vertical(1281)
    elseif y == 315 then
        stair(1158, -1)
    elseif y == 255 then
        stair(978, -1)
    elseif y == 195 then
        stair(798, -1)
    elseif y == 135 then
        stair(618, -1)
    elseif y == 75 then
        vertical(551)
    elseif y == 45 then
        stair(597, 1)
    elseif y == -15 then
        stair(687, 1)
    elseif exit then
        move(1)
    else
        local k
        if y == -234 then
            k = 1
        elseif y == -182 then
            k = x < 927 and 2 or 3
        elseif y == -130 then
            k = x < 895 and 4 or x < 963 and 5 or 6
        end
        if k == goal then return align(barrels[k], 7) end
        if y == -75 then
            vertical(barrels[goal == 2 and 4 or goal == 3 and 6 or goal == 1 and 5 or goal])
        elseif not k then
            move(0)
        elseif (k >= 4 and goal <= 3) or ((k == 2 or k == 3) and goal == 1) then
            local target = k <= 3 and 1 or (k == 6 or k == 5 and goal == 3) and 3 or 2
            local aim, center = barrels[target], barrels[k]
            local miss = s.miss and s.miss.aim == aim and s.miss
            if align(jump.origin(center, aim, 14, miss)) then
                jump.launch(s, u, p, t, aim > center and 1 or -1, aim, "short")
            end
        else
            move(barrels[goal] >= barrels[k] and 1 or -1)
        end
    end
end

function M.step(ctx, s, goal, wait_gate)
    local c, p, map, t = ctx.game.character, ctx.game.player, ctx.game.world.map_id, ctx.tick.time
    if s.goal ~= goal then
        s.goal, s.start, s.still, s.grab = goal, t, nil, nil
        s.floor, s.miss = nil, nil
    end
    if s.enter then
        if t - s.enter < 0.30 then
            p.move("up")
        else
            p.move(nil)
        end
        if t - s.enter > 6 then return nil, "puzzle_gate_not_confirmed" end
        return
    end
    local reached
    if map == 103000801 then
        reached = rope(c, p, s, t, goal)
    else
        reached = stand(ctx, s, t, goal, map == 103000802)
    end
    if not reached then
        s.still = nil
        if t - s.start > 60 then return nil, "puzzle_route_timeout" end
        return
    end
    s.start, s.still = t, s.still or t
    if t - s.still < 0.32 then return end
    if goal ~= 9 then return true end
    if wait_gate then return end
    s.enter = t
    p.move("up")
end

return M
