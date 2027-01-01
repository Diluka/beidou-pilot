-- 使用药品和为其预留背包格是两件事。按本拍全包决定留哪一格，不依赖物品来源。
local adventurer_jobs = require("lib.profession.skill_templates").adventurer_jobs
local M = {}

local protected = {
    [4000003] = true, [4000004] = true, [4000008] = true, [4000010] = true, [4000016] = true, [4161001] = true,
    [4001007] = true, [4001008] = true, -- 废都组队凭证。
    [4006000] = true, [4006001] = true, -- 魔法石、召回石也是技能耗材。
    [2000016] = true, [2000018] = true, -- 指导书补药会抵扣本轮采购。
    [2049003] = true, [2049100] = true, [2340000] = true, -- 白医、混沌、祝福。
    [1002391] = true, [1002419] = true, [1082149] = true, [1102041] = true, [1102042] = true,
    [1102084] = true, [1102086] = true, [1442018] = true,
}
local one_stack = {
    [2000004] = true, [2000005] = true, -- 特殊药水、超级药水。
    [2040804] = true, [2040805] = true, [2040810] = true, [2040811] = true,
    [2040815] = true, [2040817] = true, [2040916] = true, -- 稀有手套卷、盾牌卷。
}
local chairs = {[3010019]=true, [3010063]=true, [3010064]=true, [3010073]=true, [3010099]=true, [3010111]=true}
-- 仅这三种受限物在 1.12 实测有 NPC 收购行。其他交易限制仍然保护。
local npc_only = {[3010019]=true, [3010111]=true, [2044907]=true}
local flags = {"quest", "questItem", "pquest", "cash", "notSale", "only", "onlyEquip", "expireOnLogout",
    "timeLimited", "accountSharable", "setItemID", "superiorEqp", "mcType"}

function M.protected(id)
    return protected[id] or (id >= 4030000 and id < 4100000)
end

function M.ordinary(item, id)
    if not item or not item.info or not item.info.known then return false end
    local info = item.info
    if info.tradeBlock and info.tradeBlock ~= 0 and not (info.plain and npc_only[id]) then return false end
    for _, key in ipairs(flags) do
        if info[key] and info[key] ~= 0 then return false end
    end
    return true
end

function M.reserve(game, policy)
    local keep = {}
    for _, row in ipairs(game.inventory.items) do
        local id, n = row.item_id, row.quantity
        local facts = policy.items[id]
        if one_stack[id] or chairs[id] or facts and facts.spec and (facts.spec.stat or facts.spec.buff) then
            local prior = keep[id]
            if not n or n < 1 then
                keep[id] = false -- 同号数量不全，无法比较哪一栈应留。
            elseif prior == nil or prior and (n > prior.quantity or n == prior.quantity and row.slot < prior.slot) then
                keep[id] = row
            end
        end
    end
    return keep
end

function M.surplus(row, facts, p, keep)
    local id, kind = row.item_id, row.inventory_type
    if kind == 4 then return true end
    if keep[id] == false or keep[id] and keep[id].slot == row.slot then return false end
    if kind == 3 then return facts.info.plain and chairs[id] and row.quantity == 1 end
    if kind ~= 2 then return false end
    if facts.info.ammo or facts.info.arrow then
        -- 只认已知职业，当前武器优先兜底（含能用两种箭的魔法手套）。
        if not adventurer_jobs[p.job] or not p.weapon_id or p.counts[id] == false then return false end
        local family, weapon, group = p.job // 100, p.weapon_id // 10000, id // 10000
        if group == 207 then return family ~= 4 and weapon ~= 147 end
        if group == 233 then return family ~= 5 and weapon ~= 149 end
        if group == 206 then return family ~= 3 and weapon ~= 145 and weapon ~= 146 and p.weapon_id ~= 1472063 end
        return false
    end
    if facts.info.plain then
        return id // 10000 == 204 or id >= 2030000 and id <= 2030007 or id == 2030019 or id == 2030020
            or id >= 2101001 and id <= 2101005
    end
    local spec = facts.spec
    if id < 2000000 or id >= 2030000 or not spec or spec.moveTo or spec.special or spec.other or spec.buff then
        return false
    end
    if spec.stat then return true end -- 已留最大一堆，角色仍可用，不额外囤积。
    -- 只清能确认是纯恢复的非主力药。购买目标、当前有效库存、宠物实际绑定各自独立。
    if not p.current_medicine or p.current_medicine[id] or p.items[id] or p.hp_item == id or p.mp_item == id
        or p.counts[id] == false or p.pet_medicine_unknown or p.pet_hp == id or p.pet_mp == id then return false end
    local hp, mp = spec.hp or spec.hpR, spec.mp or spec.mpR
    if hp and (hp <= 0 or not p.roles.hp or not p.roles.hp.safe) then return false end
    if mp and (mp <= 0 or not p.roles.mp or not p.roles.mp.safe) then return false end
    return hp ~= nil or mp ~= nil
end

return M
