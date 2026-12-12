-- 首购跨会话交接。只保存选定清单和核验进度；上一笔由宿主原样带回，绝不从进度重发。
local catalog = require("lib.care.catalog")
local pet = require("lib.care.pet")
local M = {}

local function positive(value)
    return type(value) == "number" and value > 0 and math.tointeger(value)
end

local function serial(value)
    return type(value) == "string" and value:match("^[1-9]%d*$")
end

-- 原生终态有深度、节点数限制。清单按购买顺序压成一行，恢复时还要比对当前预设。
local function manifest(plan)
    local entries = {}
    for i, item in ipairs(plan.items) do
        entries[i] = ("%d:%d:%d;"):format(item.item_id, item.sn, item.price)
    end
    return table.concat(entries)
end

local function restore(state, saved)
    for _, preset in ipairs(catalog.presets) do
        if preset.pet_id == saved.pet_id then state.preset = preset; break end
    end
    if not state.preset then return end
    local offers = {}
    for id, sn, price in saved.manifest:gmatch("(%d+):(%d+):(%d+);") do
        offers[tonumber(id)] = {item_id = tonumber(id), sn = tonumber(sn), price = tonumber(price)}
    end
    local plan = catalog.plan(state.preset, offers)
    if not plan or manifest(plan) ~= saved.manifest then return end
    state.plan, state.attempted = plan, {}
    state.index, state.remaining = saved.bought + 1, plan.total
    for i = 1, saved.bought do state.remaining = state.remaining - plan.items[i].price end
    return offers
end

-- 背包中唯一的宠物必须与角色快照中的实例、槽位一致。装备离开背包不等于已经穿戴。
local function snapshot(game)
    local inv, actor = game.inventory, game.character
    local care = actor and actor.pet_care
    if not inv or inv.status ~= "ok" or inv.checksums_valid ~= true or not inv.items
        or (inv.unavailable and #inv.unavailable > 0) or not care or not positive(actor.id)
        or care.character_id ~= actor.id or not positive(care.generation) or care.inventory_complete ~= true
        or not care.pets or not care.login_equipment then return nil, "pet_inventory_unknown" end
    local facts = {generation = care.generation, slots = {}, equipment = {}, count = 0}
    local cash, used = nil, {}
    for _, item in ipairs(inv.items) do
        local id, slot = item.item_id, item.slot
        if not positive(id) then return nil, "pet_inventory_unknown" end
        local family = id // 10000
        if family == 500 then
            if cash or item.inventory_type ~= 5 or not positive(slot) then return nil, "pet_changed" end
            cash = item
        elseif family == 180 or family == 181 then
            if item.inventory_type ~= 1 or not positive(slot) or slot > 24 or used[slot] or facts.slots[id] then
                return nil, "equipment_changed"
            end
            facts.slots[id], facts.equipment[id], used[slot] = slot, false, true
            facts.count = facts.count + 1
        end
    end
    for _, id in pairs(care.login_equipment) do
        if not positive(id) or facts.equipment[id] ~= nil then return nil, "equipment_changed" end
        facts.equipment[id] = true
        facts.count = facts.count + 1
    end
    local target = care.pets[1]
    if not cash then
        if #care.pets ~= 0 or care.active_count ~= 0 or facts.count ~= 0 then return nil, "pet_items_present" end
        for _, item in ipairs(inv.equipped or {}) do
            local family = item.item_id // 10000
            if family == 500 or family == 180 or family == 181 then return nil, "pet_items_present" end
        end
        facts.owned = false
    else
        if #care.pets ~= 1 or target.item_id ~= cash.item_id or target.slot ~= cash.slot
            or not serial(target.instance) or type(target.active) ~= "boolean"
            or care.active_count ~= (target.active and 1 or 0) then return nil, "pet_changed" end
        facts.owned, facts.active = true, target.active
        facts.pet_id, facts.slot, facts.instance = target.item_id, target.slot, target.instance
    end
    return facts
end

function M.step(job, game, operation, result)
    local kind, saved = operation.kind, job.startup
    local first = not saved
    if first then
        if kind ~= "pet_offers" and kind ~= "pet_offers_login" then return nil, "pet_step_mismatch" end
        saved = {bought = 0, worn = 0}
        job.startup = saved
    elseif saved.phase ~= kind then
        return nil, "pet_step_mismatch"
    end
    -- 只在产生下一步时重新开放接续，失败或终态不能再次消费同一回执。
    saved.phase = nil
    if kind == "claim_newbie" then
        if (result.ok == true and (result.status == "claimed" or result.status == "already_claimed"))
            or (result.ok == false and result.status == "rejected") then
            saved.phase = "pet_offers"
            return {kind = saved.phase}
        end
        return nil, result.reason or "claim_unconfirmed"
    end
    if result.ok ~= true then return nil, result.reason or "pet_operation_failed" end
    local obs, reason = snapshot(game)
    if not obs then return nil, reason end
    local state = pet.new()
    if not first then
        obs.offers = restore(state, saved)
        if not obs.offers then return nil, "offer_changed" end
    end

    if kind == "pet_offers" or kind == "pet_offers_login" then
        if result.status == "stored_in_locker" then return nil, "stored_in_locker" end
        if result.status ~= "quoted" then return nil, "offer_unverified" end
        if obs.owned then return nil, "pet_items_present" end
        obs.nx_credit, obs.offers = result.credit, {}
        for id, sn in pairs(catalog.sn) do
            local offer = result.offers and result.offers[tostring(id)]
            if not offer and result.ambiguous_offers then offer = result.ambiguous_offers[tostring(sn)] end
            obs.offers[id] = offer
        end
        state.claim_requested = not first
    else
        local items = state.plan.items
        if kind == "pet_buy" then
            local item = items[state.index]
            if not item or operation.pet_id ~= saved.pet_id or operation.item_id ~= item.item_id
                or operation.sn ~= item.sn or operation.price ~= item.price or operation.credit ~= saved.credit
                or result.status ~= "delivered" or not serial(result.instance) or not positive(result.slot)
                or obs.generation <= saved.generation then return nil, "purchase_unconfirmed" end
            if item.kind == "pet" then
                -- 宿主穿戴操作的实例参数仅接受正 uint32；无法交接时不再购买配套装备。
                local instance = tonumber(result.instance)
                if not instance or instance > 0xffffffff then return nil, "pet_instance_unknown" end
                saved.instance, saved.slot = result.instance, result.slot
            elseif obs.slots[item.item_id] ~= result.slot then
                return nil, "delivery_mismatch"
            end
            -- 仅为 pet.step 还原待核验的上一笔；价格、商品和实际余额变化由它逐项比较。
            state.pending = {kind = "buy", seq = state.seq, item_id = item.item_id, sn = item.sn,
                price = item.price, credit_before = saved.credit}
            obs.result = {seq = state.seq, ok = true, delivered = true, item_id = result.item_id,
                sn = result.sn, price = result.price}
            obs.nx_credit = result.credit_after
            saved.bought = state.index
        elseif kind == "pet_summon" then
            if operation.item_id ~= saved.pet_id or operation.slot ~= saved.slot or result.status ~= "active"
                or not obs.active then return nil, "summon_unconfirmed" end
        elseif kind == "pet_wear" then
            local item = items[saved.worn + 2]
            if not item or operation.item_id ~= item.item_id or operation.pet_id ~= saved.pet_id
                or operation.instance ~= tonumber(saved.instance) or operation.slot ~= saved.wear_slot
                or result.status ~= "equipped" or result.item_id ~= item.item_id or result.slot ~= operation.slot
                or result.pet_id ~= saved.pet_id or result.instance ~= operation.instance or not obs.active
                or obs.generation <= saved.generation then return nil, "equip_unconfirmed" end
            saved.worn = saved.worn + 1
        end
        if obs.pet_id ~= saved.pet_id or obs.instance ~= saved.instance or obs.slot ~= saved.slot then
            return nil, "pet_changed"
        end
        -- 已交付的装备必须全部仍在，已穿戴的前缀也不能退回背包或换成别的物品。
        if obs.count ~= saved.bought - 1 then return nil, "equipment_changed" end
        for i = 2, saved.bought do
            if obs.equipment[items[i].item_id] ~= (i <= saved.worn + 1) then return nil, "equip_unconfirmed" end
        end
    end

    local action = pet.step(state, obs)
    if not action then return nil, state.reason end
    if first then
        saved.pet_id, saved.manifest = state.preset.pet_id, manifest(state.plan)
    end
    saved.generation = obs.generation
    if action.kind == "claim_newbie" then
        saved.phase = "claim_newbie"
        return {kind = saved.phase}
    elseif action.kind == "buy" then
        saved.phase, saved.credit = "pet_buy", math.tointeger(action.credit_before)
        return {kind = saved.phase, item_id = action.item_id, sn = action.sn, price = action.price,
            credit = saved.credit, pet_id = saved.pet_id}
    elseif action.kind == "summon" then
        saved.phase = "pet_summon"
        return {kind = saved.phase, item_id = math.tointeger(action.pet_id), slot = math.tointeger(saved.slot)}
    elseif action.kind == "equip" then
        saved.phase, saved.wear_slot = "pet_wear", math.tointeger(obs.slots[action.item_id])
        return {kind = saved.phase, item_id = action.item_id, slot = saved.wear_slot,
            pet_id = math.tointeger(saved.pet_id), instance = tonumber(saved.instance)}
    end
    return nil, "pet_step_mismatch"
end

return M
