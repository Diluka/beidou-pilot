-- 第八关的数字按 area 顺序。走出短踏板会掉到下一层，每次接地都按实际高度重选动作。
local areas = require("lib.lpq.board").areas
local jump = require("lib.movement.jump")
local gate = require("lib.party_quest.gate")
local M = {}

-- 下层两段楼梯相隔 224。每个起跳点都在本级与上方踏板的重叠区，包含跳高不同的中途落点。
local stairs = { [230] = 135, [197] = 125, [175] = 100, [153] = 90, [85] = -80, [63] = -55, [41] = -43 }

function M.route(y, goal)
    if y > 6 then
        local level = y > 230 and y - 224 or y
        if stairs[level] then return stairs[level], "jump" end
        -- 两侧斜坡可直接步行，上到平地再折返。
        if level >= 118 and level <= 131 then return -96, "jump" end
        if level <= 19 then return 135, "walk" end
    elseif y == 6 then
        return 140, "jump"
    elseif y == -27 then
        return 130, "jump"
    elseif y == -49 then
        return 104, "jump"
    elseif y == -71 then
        return 90, "jump"
    elseif y == -391 and goal == "gate" then
        return -120, "stand"
    elseif y >= -223 and y <= -93 then
        -- 数字箱之间留有窄缝，先朝目标列走，落到同列后再上下跳；加跳越层也能回落。
        local area = areas[goal]
        if area then
            local x = area[1] + area[3] // 2
            local height = goal <= 2 and -223 or goal <= 5 and -184 or -145
            if y == height then return x, "stand" end
            return x, y > height and "jump" or "down"
        end
        -- 蓝气球和梯子都从右侧第一块短踏板上去；从箱上或气球旁走落也经此处。
        if goal == "npc" then
            if y <= -204 and y >= -217 then return 159, "stand" end
            if y == -182 then return 138, "jump" end
            if y == -160 then return 111, "jump" end
            if y == -138 then return 98, "jump" end
        elseif y == -138 then
            return 49, "up"
        end
        return 49, "jump"
    end
end

function M.step(ctx, s, goal, wait_gate)
    local c, p, t = ctx.game.character, ctx.game.player, ctx.tick.time
    if s.enter then
        local reason = gate.press(ctx, s, 6, true)
        return nil, reason and "puzzle_" .. reason
    end
    if s.goal ~= goal then
        s.goal, s.start, s.still, s.floor = goal, t, nil, nil
        s.precise = true
        if s.hold then
            p.move(nil)
            p.jump(false)
            s.hold = nil
        end
    end
    if t - s.start > 60 then return nil, "puzzle_route_timeout" end
    if c.on_rope then
        s.hold, s.floor, s.still, s.climbing = nil, nil, nil, true
        p.jump(false)
        p.move("up")
        return
    end
    -- 横向移动不会覆盖纵轴，登顶先放开上，避免还没排到过门就触发传送。
    if s.climbing then
        p.move(nil, "y")
        s.climbing = nil
    end
    -- 下穿和抓梯都要先按方向再起跳。抓梯时空中持续按上，不能让普通跳跃的空中转向覆盖。
    if s.hold then
        local elapsed = t - s.hold.at
        if elapsed < 0.06 then return end
        if not s.hold.jumped then
            if not p.jump() then return nil, "jump_rejected" end
            s.hold.jumped = t
            return
        end
        if t - s.hold.jumped < 0.15 then return end
        p.jump(false)
        if s.hold.dir == "up" and not c.on_ground then return end
        p.move(nil)
        s.hold = nil
        return
    end

    local u, reason = jump.observe(s, c, p, t)
    if not u then
        s.still = nil
        return nil, reason
    end
    local x, action = M.route(math.floor(u.y + 0.5), goal)
    if not x then return nil, "puzzle_unknown_floor" end
    local aligned, rejected = jump.align(p, u, x, action == "stand" and 8 or 4)
    if not aligned or not u.ready then
        s.still = nil
        return nil, rejected
    end
    if action == "stand" then
        s.start, s.still = t, s.still or t
        if t - s.still < 0.32 then return end
        if goal ~= "gate" then return true end
        if not wait_gate then return nil, gate.press(ctx, s, 6, true) end
    elseif action == "jump" then
        local _, err = jump.launch(s, u, p, t, 0, x, "vertical")
        return nil, err
    elseif action == "up" or action == "down" then
        if not p.move(action) then return nil, "move_rejected" end
        s.hold, s.floor = { at = t, dir = action }, nil
    end
end

return M
