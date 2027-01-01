-- 保持同一方向时，原版可能在门后没有继续行走。同拍清除再写入不会形成新的按键边沿。
local jump = require("lib.movement.jump")
local M = {}

-- 普通路段进入容差就停，需精确站位时按同一步脚点速度提前制动。
function M.approach(p, position, target, margin, precise, can_stop)
    if precise then return jump.align(p, position, target, margin) end
    local delta = target - position.x
    if can_stop and math.abs(delta) <= margin then
        p.move(nil)
        return true
    end
    local ok, why = p.move(delta > 0 and "right" or "left")
    if not ok then return false, why or "move_rejected" end
    return false
end

function M.step(state, c, p, now, direction)
    local pose = c.physics
    local stop = state.walk_stop
    if
        not c.on_ground
        or not c.action_idle
        or not pose
        or not pose.update_id
        or not pose.velocity
        or pose.velocity.x ~= 0
        or pose.on_ground == false
    then
        state.walk_stop = nil
    else
        local x, y = pose.x or c.x, pose.y or c.y
        if not stop or stop.x ~= x or stop.y ~= y or stop.dir ~= direction or now - stop.at > 0.25 then
            stop = { x = x, y = y, dir = direction, since = now, update = pose.update_id }
            state.walk_stop = stop
        elseif not stop.release and now - stop.since >= 2 and pose.update_id > stop.update then
            stop.release = now
        end
        stop.at = now
        -- 只松水平轴。下一次调用仍由路线按实时位置决定，绝不补按跳跃、攀爬或传送。
        if stop.release and now - stop.release < 0.2 then return p.move(nil, "x") end
    end
    return p.move(direction)
end

return M
