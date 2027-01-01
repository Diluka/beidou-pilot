-- 第六关：每排只有一个门向上，另两个回 st00。正确门落在下一排最左箱，未必是下一道答案。
local jump = require("lib.movement.jump")
local gate = require("lib.party_quest.gate")
local M = {}

-- 922010600 的 h000..h044，按排从下往上。高度取脚下地形，不取略有偏差的门坐标。
local rows = {
    { x = 232, y = -554, left = 48, base = -516 },
    { x = -49, y = -723, left = -225, base = -684 },
    { x = 61, y = -913, left = 61, base = -874 },
    { x = -142, y = -1090, left = -232, base = -1051 },
    { x = 144, y = -1267, left = 49, base = -1228 },
    { x = -222, y = -1437, left = -222, base = -1398 },
    { x = 45, y = -1601, left = 45, base = -1562 },
    { x = -235, y = -1769, left = -235, base = -1730 },
    { x = 138, y = -1934, left = 52, base = -1895 },
    { x = -224, y = -2127, left = -224, base = -2089 },
    { x = 231, y = -2304, left = 49, base = -2265 },
    { x = -145, y = -2476, left = -232, base = -2437 },
    { x = 50, y = -2657, left = 50, base = -2618 },
    { x = -231, y = -2822, left = -231, base = -2783 },
    { x = 234, y = -2992, left = 50, base = -2953 },
    { x = -1, y = -3162, left = -1 }, -- next00 本身是最后一次同图传送的落点。
}

function M.route(y, wait_gate, cooling)
    -- 中央短踏板重叠，竖跳至顶后往右走落第一排基座。
    if y == -527 then return rows[1].x, "walk" end
    if y >= -470 and y <= -219 then return -16, "jump" end
    for i, row in ipairs(rows) do
        if y == row.base then return row.x, "jump" end
        -- 同排三箱的脚点至多差 1 像素。横走掉入箱缝后，按基座高度重新对齐起跳。
        if math.abs(y - row.y) <= 1 then
            if i == #rows and wait_gate then return row.x, "queue", i end
            return row.x, cooling and "wait" or "press", i
        end
    end
end

function M.landed(from, x, y)
    local next_row = rows[from + 1]
    return next_row and x and y and math.abs(x - next_row.left) <= 40 and math.abs(y - next_row.y) <= 1
end

function M.step(ctx, s, q)
    local c, p, now = ctx.game.character, ctx.game.player, ctx.tick.time
    s.scene, s.start, s.precise = s.scene or q.scene, s.start or now, true
    if q.scene ~= s.scene then return "failed", "numbers_scene_changed" end
    if s.enter then
        -- 同图门下一拍就松开：落点本身也是门，不能把按上带到下一排。
        if s.row < #rows then
            p.move(nil)
            local pose = c.physics
            if c.on_ground and pose and pose.on_ground and M.landed(s.row, pose.x, pose.y) then
                s.ready_at, s.start = s.pressed_at + 1.2, now -- 冷却从本次实际按上起算。
                s.enter, s.wait_input, s.floor, s.still = nil, nil, nil, nil
                return
            end
        end
        local reason = gate.press(ctx, s, 6, true)
        if reason then return "failed", reason end
        return
    end

    if now - s.start > 60 then return "failed", "numbers_route_timeout" end
    local u, reason = jump.observe(s, c, p, now)
    if not u then
        s.still = nil
        if reason then return "failed", reason end
        return
    end
    local x, action, row = M.route(math.floor(u.y + 0.5), q.wait_gate, s.ready_at and now < s.ready_at)
    if not x then return "failed", "numbers_unknown_floor" end
    q.phase = row and "numbers_" .. row or "numbers_climb"
    local aligned, rejected = jump.align(p, u, x, 8)
    if rejected then return "failed", rejected end
    if not aligned or not u.ready then
        s.still = nil
        return
    end
    if action == "jump" then
        local _, err = jump.launch(s, u, p, now, 0, x, "vertical")
        if err then return "failed", err end
    elseif action == "queue" then
        q.phase, s.start, s.queued = "numbers_queue", now, s.queued or now
        p.stop("owned")
        if now - s.queued > 60 then return "failed", "gate_queue_timeout" end
    elseif action == "press" then
        s.still = s.still or now
        if now - s.still < 0.32 then return end
        s.row = row
        local err = gate.press(ctx, s, 6, true)
        if err then return "failed", err end
    end
end

return M
