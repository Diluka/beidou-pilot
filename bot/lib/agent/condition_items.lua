-- 只认北斗 1.12 普通怪物掉落表中、原版 Consume IMG 仅含正向属性和 time 的常见药。
-- 背包没有来源字段。同号库存一视同仁；不采购，不使用活动、限时或混合恢复品。
local M = {}
local buffs = {
    [2002000] = { AVOID = 5 },
    [2002001] = { SPEED = 8 },
    [2002002] = { MATK = 5 },
    [2002003] = { MATK = 10 },
    [2002004] = { WATK = 5 },
    [2002005] = { ACC = 5 },
    [2002006] = { WATK = 5 },
    [2002007] = { MATK = 5 },
    [2002008] = { ACC = 10 },
    [2002009] = { AVOID = 10 },
    [2002010] = { SPEED = 10 },
    [2002011] = { WDEF = 30 },
    [2012000] = { WATK = 8 },
    [2012001] = { AVOID = 10 },
    [2012002] = { MATK = 10 },
    [2012003] = { WDEF = 10 },
    [2022024] = { WATK = 8 },
    [2022025] = { WATK = 8 },
    [2022026] = { MATK = 10 },
    [2022027] = { MATK = 10 },
}

-- UseItemHandler 的万能药走 dispelDebuffs：包含减速，不含眩晕、诱惑和活死人。
local curable = { CURSE = true, DARKNESS = true, POISON = true, SEAL = true, WEAKEN = true, SLOW = true }
M.curable = curable

function M.reserved(id)
    return id == 2050004 or buffs[id] ~= nil
end

function M.cleanse(stock, active)
    if not stock or not active or (stock[2050004] or 0) <= 0 then return end
    local diseases = {}
    for stat, value in pairs(active) do
        if curable[stat] and value.disease then diseases[stat] = true end
    end
    if next(diseases) then
        return { kind = "item", id = 2050004, priority = 1, cleanses = diseases, quantity = stock[2050004] }
    end
end

function M.add_buffs(candidates, stock)
    for id, quantity in pairs(stock) do
        local effects = buffs[id]
        if effects and quantity > 0 then
            candidates[#candidates + 1] = {
                kind = "item",
                id = id,
                quantity = quantity,
                effects = effects,
                priority = effects.WDEF and 2 or 3,
            }
        end
    end
end

return M
