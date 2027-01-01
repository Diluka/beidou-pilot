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

-- 行程中仍优先同一件落地物。两张票离得很近时，走向绳轴可能反复交换距离排名。
function M.nearest(c, drops, item, accept, preferred)
    if not item then return end
    local best, distance
    for _, drop in ipairs(drops) do
        if drop.item_id == item and drop.landed and drop.x and drop.y and (not accept or accept(drop)) then
            if preferred and drop.object_id == preferred then return drop end
            local d = (drop.x - c.x) ^ 2 + (drop.y - c.y) ^ 2
            if not best or d < distance or d == distance and drop.object_id < best.object_id then
                best, distance = drop, d
            end
        end
    end
    return best
end

-- 多层地图按额外的换层成本比较，同距按名册先后。
function M.collector(workers, players, drop, vertical)
    local best, cost
    for _, id in ipairs(workers) do
        local peer = players[id]
        if peer then
            local d = math.abs(peer.x - drop.x) + (vertical or 1) * math.abs(peer.y - drop.y)
            if not cost or d < cost then
                best, cost = id, d
            end
        end
    end
    return best
end

-- 掉落目的地可能在人物可走范围外。走到墙边尝试拾取，不把墙后的坐标当作可跳上的平台。
function M.stand(x, wall)
    if wall and math.abs(x) >= wall then return x < 0 and -wall or wall, 2 end
    return x, 12
end

return M
