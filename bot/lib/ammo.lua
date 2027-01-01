-- 与 RangedAttackHandler 对齐。补给和选技只把达到使用等级的弹药算作可用余量。
local M = {}

function M.usable(level, id)
    if id == 2070007 or id == 2070018 then return (level or 0) >= 70 end
    -- 2331、2332 是专用弹，不能给普通枪击抵扣库存或计入消耗。
    if id // 10000 == 233 and id // 1000 ~= 2330 then return false end
    if id == 2070016 then return (level or 0) >= 50 end
    return id // 10000 ~= 233 or (level or 0) >= (id % 10) * 20 + 10
end

-- 原生可单独漏读消耗栏。未读全时不能报告耗尽，两个小栈也不能拼成一发。
function M.stock(inv, family, level)
    if not inv or inv.status ~= "ok" or inv.checksums_valid ~= true or not inv.items
        or inv.capacities and not inv.capacities["2"] then return end
    local n = 0
    for _, item in ipairs(inv.items) do
        if item.item_id // 1000 == family and M.usable(level, item.item_id) then
            if not item.quantity or item.quantity < 0 then return end
            n = math.max(n, item.quantity)
        end
    end
    return n
end

return M
