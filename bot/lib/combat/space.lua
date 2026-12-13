-- 评估尚未前往的落脚点，不干预当前位置已能打出的攻击。
-- 受击框仅作为挤占空间的估计，不代表怪物主动攻击范围或角色一定无伤。
local range = require("lib.hunt_range")
local band = require("lib.hunt.band")
local M = {}

function M.room(world, platform, shot, mob, origin)
    local occupied = {}
    local single = (shot.mob_count or 1) == 1
    local projectile = shot.effects[1].geometry.melee_guard
    for _, other in ipairs(world.mobs) do
        if other.active ~= false and other.can_fly ~= true and (not other.hp_percent or other.hp_percent > 0)
            and other.x and other.y and other.x >= platform.left and other.x <= platform.right then
            local r = other.attack_rect
            occupied[#occupied + 1] = {left = r and r.left or other.x, right = r and r.right or other.x,
                y = other.y, target = other.object_id == mob.object_id}
        end
    end
    if #occupied == 0 then return end
    return function(x, y, tolerance)
        local overlaps = 0
        for _, r in ipairs(occupied) do
            if math.abs(y - r.y) <= 12 then
                -- 近身这一只不必强行后撤；过窄的平台不能把刹停区架在怪物身上。
                if r.left <= x + tolerance and r.right >= x - tolerance then
                    overlaps = overlaps + 1
                    if projectile or math.max(r.left - platform.left, platform.right - r.right) <= 2*tolerance
                        or single and overlaps > 1 then return false end
                end
                -- 在同台为单攻拉距或靠近时，不穿过别的怪去追更远的一只。
                if single and origin and not r.target and (origin < r.left and x >= r.left
                    or origin > r.right and x <= r.right) then return false end
            end
        end
        return true
    end
end

-- 只在本拍本区实际可覆盖至少两只时优先用群攻。左右动作不能累加，
-- 不为凑数量要求移动，命中上限和技能消耗由已学等级决定。
function M.coverage(shot, list, c, facing, incidental, assignment, scope)
    if facing ~= "left" and facing ~= "right" then return nil, 0 end
    local best, count, direction, preferred = nil, 0, nil, 0
    for _, dir in ipairs({facing, facing == "right" and "left" or "right"}) do
        local first, n, seen = nil, 0, {}
        for _, mob in ipairs(list) do
            if not seen[mob.object_id] and range.evaluate(shot, c, mob, dir) == "inside" then
                seen[mob.object_id] = true
                first, n = first or mob, n + 1
                if n >= shot.mob_count then break end
            end
        end
        -- 主攻至少覆盖一只才考虑顺带伤害；不能只因旁边有一群别的怪就转身。
        local primary = n
        if first and incidental and n < shot.mob_count then
            for _, other in ipairs(incidental) do
                if other.active ~= false and (not other.hp_percent or other.hp_percent > 0)
                    and band.target(assignment, other.x, scope)
                    and other.object_id and not seen[other.object_id] and range.evaluate(shot, c, other, dir) == "inside" then
                    seen[other.object_id] = true
                    n = n + 1
                    if n >= shot.mob_count then break end
                end
            end
        end
        if primary > preferred or primary == preferred and n > count then
            best, count, direction, preferred = first, n, dir, primary
        end
        if shot.effects[1].facing == "independent" or primary == shot.mob_count then break end
    end
    return best, count, direction
end

return M
