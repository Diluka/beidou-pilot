-- 一次平台跳跃的反馈。路线决定去哪、允许从哪里起跳；这里不认识地图和平台编号。
local M = {}
local abs = math.abs

function M.move(p, side)
    if side == 0 then return p.move(nil) end
    return p.move(side > 0 and "right" or "left")
end

-- 反向输入每 30ms 减速约 6px/s，松向则几乎保速。跨缺口还要保证制动后够得着近沿。
local function steer(f, u)
    local side, vx = f.side, u.vx
    if f.mode == "carry" or f.mode == "wall" then return side end
    if side == 0 or f.mode == "coast" then return 0 end
    local remaining = (f.aim - u.x) * side
    if vx * side > 0 and remaining <= vx * vx / 400 then
        if f.mode == "runup" and f.target_y then
            local time = (u.vy + math.sqrt(math.max(0, u.vy * u.vy + 4000 * (f.target_y - u.y)))) / 2000
            local brake = math.min(time, abs(vx) / 200)
            if remaining > (abs(vx) - 100 * brake) * brake then return side end
        end
        return -side
    end
    if f.mode == "runup" and remaining > 0 then return side end
    return 0
end

-- 脚点、接地和速度必须来自同一步。只有旧观察没有整份物理位姿时才沿用显示坐标。
function M.observe(s, c, p, t, trace)
    local pose = c.physics
    local id = pose and pose.update_id
    local v = pose and pose.velocity
    local f = s.flight
    if
        c.on_ground == nil
        or c.on_rope
        or not v
        or not v.x
        or not v.y
        or (id and (not pose.x or not pose.y or pose.on_ground ~= c.on_ground))
        or (not id and (s.precise or pose.x or pose.y or pose.on_ground ~= nil))
    then
        s.floor = nil
        if s.jump_held then
            p.jump(false)
            s.jump_held = nil
        end
        p.move(nil)
        return
    end
    if id then s.precise = true end
    local u = {
        x = id and pose.x or c.x,
        y = id and pose.y or c.y,
        vx = v.x,
        vy = v.y,
        update = id,
        fh = pose.support_foothold_id,
        trace = trace,
    }
    if f and c.on_ground and not f.air and t - f.at < 0.10 then return end
    if s.jump_held then
        p.jump(false)
        s.jump_held = nil
    end
    if not c.on_ground then
        s.floor = nil
        if f and not f.air then
            f.air = true
            if trace then trace("air", f.aim) end
        end
        if not M.move(p, f and steer(f, u) or 0) then return nil, "move_rejected" end
        return
    end
    local event
    if f then
        if not f.air and (t - f.at < 0.33 or id and f.update and id <= f.update) then
            p.move(nil)
            return
        end
        event = f.air and "land" or "no_air"
        if trace then trace(event, f.aim) end
        s.flight = nil
        f.travel = f.air and u.x - f.x or nil
        p.move(nil)
    end
    -- 支撑号只用来识别换脚，不当成导航平台号。斜坡助跑允许沿同一支撑改变高度。
    local floor, still = s.floor, abs(u.vx) < 3
    if not c.action_idle or still and abs(u.vy) >= 3 then
        s.floor = nil
    elseif not id then
        u.ready = true
    else
        if
            not floor
            or floor.still ~= still
            or (still and abs(floor.y - u.y) >= 1)
            or (u.fh and floor.fh and u.fh ~= floor.fh)
            or id < floor.update
        then
            floor = { fh = u.fh, y = u.y, still = still, update = id, samples = 1 }
            s.floor = floor
        elseif id > floor.update then
            floor.update, floor.samples = id, floor.samples + 1
            floor.fh = u.fh or floor.fh
        end
        u.ready = floor.samples >= (u.fh and 2 or 3)
    end
    return u, event, f
end

function M.launch(s, u, p, t, side, aim, mode, target_y)
    if not u.ready or s.last_jump and t - s.last_jump < 0.33 then
        p.move(nil)
        return false
    end
    if not M.move(p, side) then return false, "move_rejected" end
    if not p.jump() then
        p.move(nil)
        return false, "jump_rejected"
    end
    s.flight = { x = u.x, y = u.y, update = u.update, at = t, side = side, aim = aim, mode = mode, target_y = target_y }
    s.last_jump, s.jump_held, s.floor = t, true, nil
    if u.trace then u.trace("launch", aim) end
    return true
end

-- 地面松向减速约 800px/s²。进入制动区不等于站稳；滑过许可区后重新对齐。
function M.align(p, u, dest, margin)
    local dx, vx = dest - u.x, u.vx
    if abs(dx) <= margin or dx * vx > 0 and abs(dx) <= vx * vx / 1600 + 3 then
        p.move(nil)
        return abs(dx) <= margin and abs(vx) < 3
    end
    if not M.move(p, dx) then return false, "move_rejected" end
    return false
end

-- 用实际横移反推下一次起点，始终把整个对齐区间留在规划允许的范围内。
function M.origin(center, aim, radius, miss)
    local side = aim == center and 0 or aim > center and 1 or -1
    local margin = math.min(radius, side == 0 and 6 or 4)
    local x = center - side * math.min(margin, radius - margin)
    if miss then
        margin = math.min(margin, side == 0 and 3 or 4, math.floor((radius - 1) / 2))
        local room = radius - margin
        x = miss.travel and math.max(center - room, math.min(center + room, aim - miss.travel)) or miss.x
        if side == 0 or abs(x - miss.x) <= margin then
            x = center + (miss.x >= center and -1 or 1) * math.min(room, 6)
        end
    end
    return x, margin
end

-- 仅用于已确认挡住地面行走的台阶。助跑落回原台就贴墙持向；贴墙失败则退出再助跑。
function M.stair(s, u, p, t, edge, side, lead, miss)
    local wall, distance = abs(edge - u.x) <= 4, (edge - u.x) * side
    if miss and miss.mode == "wall" then
        if distance <= lead then
            if not M.move(p, -side) then return false, "move_rejected" end
            return false
        end
        s.miss, miss = nil, nil
    end
    if not wall and (distance > lead or u.vx * side <= 0 or miss) then
        if not M.move(p, side) then return false, "move_rejected" end
        return false
    end
    return M.launch(s, u, p, t, side, edge, wall and "wall" or "coast")
end

return M
