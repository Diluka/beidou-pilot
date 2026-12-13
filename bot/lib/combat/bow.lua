-- 原版自己决定挥弓还是放箭。任一侧有第二只贴身怪就让常规战斗重新挑选站位。
local terrain = require("lib.terrain")
local M = {name = "bow_contact"}

function M.contact(graph, world, shot, facing)
    if shot.weapon_id ~= 1452051 then return end
    local guard = shot.effects[1].geometry.melee_guard
    local c, target = world.character
    for _, mob in ipairs(world.mobs) do
        if mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0) then
            local r = mob.attack_rect
            if not r or not r.left or not r.right or not r.top or not r.bottom then return end
            for _, box in ipairs(guard) do
                if r.left < c.x + box[3] and r.right > c.x - box[3]
                    and r.top < c.y + box[4] and r.bottom > c.y + box[2] then
                    if target then return end
                    target = mob
                    break
                end
            end
        end
    end
    if not target or not target.object_id or target.can_fly or not target.x or not target.y then return end
    local here = terrain.platform_at(graph, c.x, c.y, 12)
    if not here or terrain.platform_at(graph, target.x, target.y, 12) ~= here then return end
    local r = target.attack_rect
    if r.left < c.x and r.right > c.x then return target, facing end
    return target, target.x < c.x and "left" or "right"
end

return M
