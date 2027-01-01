-- 由任务按物品、位置和归属指定目标。拾取是保持键，每次只脉冲一拍；
-- true 只代表受理，不能替代背包和拾取广播确认。
local M = {}

function M.pulse(player, state, drop, now, interval)
    if not drop.landed or state.pick and now - state.pick < (interval or 0.45) then return false end
    local ok, reason = player.pickup()
    if not ok then return nil, reason end
    state.pick = now
    return true
end

function M.nearest(c, drops, item, accept)
    if not item then return end
    local best, distance
    for _, drop in ipairs(drops) do
        if drop.item_id == item and drop.landed and drop.x and drop.y and (not accept or accept(drop)) then
            local d = (drop.x - c.x) ^ 2 + (drop.y - c.y) ^ 2
            if not best or d < distance or d == distance and drop.object_id < best.object_id then
                best, distance = drop, d
            end
        end
    end
    return best
end

return M
