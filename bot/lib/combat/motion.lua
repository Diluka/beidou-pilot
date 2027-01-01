-- 当拍的短时近似，不修改真实受击框，不跨场景保存怪物轨迹。
local range = require("lib.hunt_range")
local space = require("lib.combat.space")
local terrain = require("lib.terrain")
local band = require("lib.hunt.band")
local M = {}

local STEPS = 3

-- 以角色为参照，按原生物理步而非脚本唤醒间隔外推。未知速度不当静止。
local function relative(c, mob)
    local p, v = c.physics, mob.velocity
    if not (v and p and p.velocity and p.step_ms and mob.attack_rect) then return end
    local dt = p.step_ms / 1000
    return (v.x - p.velocity.x) * dt, (v.y - p.velocity.y) * dt
end

-- 只用来短等即将进入射程的目标，不能以预测框代替当前射线。
function M.entering(shot, c, mob, side)
    local dx, dy = relative(c, mob)
    if not dx or dx == 0 and dy == 0 then return false end
    local r = mob.attack_rect
    local projected = {}
    for i = 1, STEPS do
        projected.left, projected.right = r.left + dx * i, r.right + dx * i
        projected.top, projected.bottom = r.top + dy * i, r.bottom + dy * i
        if range.overlaps(shot, c, projected, side) then return true end
    end
    return false
end

-- 同一目标的连续预测不能续期；没有如期进射程或分离时，交回原有追击和解围。
function M.wait(state, c, id, now)
    if state.motion_wait_id ~= id then
        state.motion_wait_id, state.motion_until = id, now + STEPS * c.physics.step_ms / 1000
    end
    return now < state.motion_until
end

-- 挥击看整张动作框，不以 65px 等起射点充当挥击前缘。
local function approach(c, mob, g, dx, dy)
    local r = mob.attack_rect
    local sign = mob.x < c.x and -1 or 1
    local left, right = r.left - c.x, r.right - c.x
    if sign < 0 then left, right = -right, -left end
    dx = dx * sign
    local top, bottom = r.top - c.y, r.bottom - c.y
    local first, contact, last, near = nil, false, false, 0
    for _, box in ipairs(g.melee_guard) do
        near = math.max(near, box[3])
        if left + math.min(0, dx * STEPS) < box[3] then
            for i = 0, STEPS do
                if left + dx * i < box[3] and right + dx * i > box[1]
                    and top + dy * i < box[4] and bottom + dy * i > box[2] then
                    first = math.min(first or i, i)
                    if i == 0 then contact = true end
                    if i == STEPS then last = true end
                end
            end
        end
    end
    if not first then return end
    return {mob = mob, step = first, gap = left + dx * first, contact = contact, sign = sign,
        near = near, separation = contact and not last and dx >= 0}
end

-- 挥击由同向任意活怪触发，不能只看主攻名单。两侧独立，背后有怪不封正面。
function M.pressure(world, shot)
    local c, g = world.character, shot.effects[1].geometry
    local danger
    for _, mob in ipairs(world.mobs) do
        local dx, dy = relative(c, mob)
        if dx and mob.object_id and mob.active ~= false and mob.hp_percent ~= 0 and mob.x then
            local risk = approach(c, mob, g, dx, dy)
            if risk then
                danger = danger or {}
                local side = risk.sign < 0 and "left" or "right"
                local old = danger[side]
                if not old or risk.step < old.step or risk.step == old.step and risk.gap < old.gap then
                    danger[side] = risk
                end
            end
        end
    end
    return danger
end

-- 不为躲开近怪追入另一群。只在脚下平台退到一步内能重新投射的站位；
-- 怪物向落点移动的余量按世界速度算，不能再扣一次角色当前速度。
function M.retreat(world, graph, shot, target, risk, assignment)
    local c, mob = world.character, risk.mob
    local speed = c.movement and c.movement.max_speed
    if not speed or target.can_fly or not target.attack_rect or not mob.y
        or shot.pressure.left and shot.pressure.right then return end
    local here = terrain.platform_at(graph, c.x, c.y, graph.model.stand_height)
    if not here then return end
    local p = graph.platforms[here]
    local sign, r = risk.sign, mob.attack_rect
    local dt = STEPS * c.physics.step_ms / 1000
    local edge = (sign > 0 and r.left or r.right) + mob.velocity.x * dt
    local t, v = target.attack_rect, target.velocity
    local projected = v and {left = t.left + v.x * dt, right = t.right + v.x * dt,
        top = t.top + v.y * dt, bottom = t.bottom + v.y * dt}
    local room = space.room(world, p, shot, target, c.x)
    local function clear(x, y, margin)
        return (c.x - x) * sign > 0 and (edge - x) * sign >= risk.near + margin
            and (target.x - c.x) * (target.x - x) >= 0
            and band.inside(assignment, x - margin, y) and band.inside(assignment, x + margin, y)
            and (not room or room(x, y, margin))
            and (not projected or range.overlaps(shot, {x = x + margin * sign, y = y}, projected,
                sign > 0 and "right" or "left"))
            and terrain.platform_at(graph, x, y, graph.model.stand_height) == here
    end
    return range.approach(shot, c, target, p, world, nil, math.min(speed, shot.effects[1].geometry.far_x / 2), clear)
end

return M
