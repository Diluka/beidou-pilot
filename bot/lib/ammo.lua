-- 与 RangedAttackHandler 对齐。补给和选技只把达到使用等级的弹药算作可用余量。
local M = {}

function M.usable(level, id)
    if id == 2070007 or id == 2070018 then return (level or 0) >= 70 end
    -- 2331、2332 是专用弹，不能给普通枪击抵扣库存或计入消耗。
    if id // 10000 == 233 and id // 1000 ~= 2330 then return false end
    if id == 2070016 then return (level or 0) >= 50 end
    return id // 10000 ~= 233 or (level or 0) >= (id % 10) * 20 + 10
end

return M
