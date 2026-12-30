-- 只盘点，不操作客户端。主动监测和显式补给共用同一张差额清单。
local defaults = require("defaults")
local M = {}
M.reward_potions = { hp = 2000016, mp = 2000018 }

local function positive(n)
    return type(n) == "number" and math.tointeger(n) and n > 0
end

-- 同版服务共享静态选店资料。可达性与代价按本角色当前位置计算。
function M.compile(data)
    local catalog = { food_id = data.food_id, shops = data.shops or {}, by_id = {}, sold = {}, medicines = {},
        commerce = data.commerce, accepts = {} }
    for _, shop in ipairs(catalog.shops) do
        for kind, value in pairs(shop.accepts or {}) do
            if value then catalog.accepts[kind] = true end
        end
        for _, id in ipairs(shop.items or {}) do
            local vendors = catalog.sold[id] or {}
            vendors[#vendors + 1] = shop
            catalog.sold[id] = vendors
        end
    end
    for _, item in ipairs(data.items or {}) do
        local id = item.item_id
        if positive(id) and id // 1000000 == 2 then
            catalog.by_id[id] = item
            -- 与 condition 的自救药选择一致。带增益的混合药不能支撑安全线或替代纯恢复药。
            if item.recovery and not item.mixed and positive(item.stack_max) then
                catalog.medicines[#catalog.medicines + 1] = item
            end
        end
    end
    return catalog
end

-- 在尚未规划路线时保留静态候选，但不让已知不可达的独售药挤掉可购替代品。
local function offered(catalog, id)
    local vendors = catalog.sold[id]
    if not vendors then return false end
    for _, shop in ipairs(vendors) do
        if shop.reachable ~= false then return true end
    end
    return false
end

-- 数量为零仍占用一个槽。保留分槽快照用于核验，不把只读 game 表留到下一帧。
local function snapshot(game, p)
    local c, inv = game.character, game.inventory
    if not c or c.status ~= "ok" or not positive(c.id) then return "character_unavailable" end
    p.character_id = math.tointeger(c.id)
    p.map_id = game.world and math.tointeger(game.world.map_id)
    if c.mesos_checksum_valid == true and (c.mesos == 0 or positive(c.mesos)) then p.mesos = math.tointeger(c.mesos) end
    if not inv or inv.status ~= "ok" or inv.checksums_valid ~= true or (inv.unavailable and #inv.unavailable > 0)
        or not inv.items or not inv.capacities or not positive(inv.capacities["2"]) then
        return "inventory_unavailable"
    end
    local capacity = math.tointeger(inv.capacities["2"])
    p.free_slots = capacity
    for _, item in ipairs(inv.items) do
        if item.inventory_type == 2 then
            local slot, id, q = item.slot, item.item_id, item.quantity
            if not positive(slot) or slot > capacity or p.slots[slot] or not positive(id) or id // 1000000 ~= 2 then
                return "slot_unavailable"
            end
            p.free_slots = p.free_slots - 1
            id, slot = math.tointeger(id), math.tointeger(slot)
            q = (q == 0 or positive(q)) and math.tointeger(q) or nil
            p.slots[slot] = { item_id = id, quantity = q }
            if q and p.counts[id] ~= false then
                p.counts[id] = (p.counts[id] or 0) + q
            else
                p.counts[id] = false -- 未知，区别于整包没有此物品。
            end
        end
    end
    if inv.equipped then
        p.weapon_id = 0
        for _, item in ipairs(inv.equipped) do
            if item.slot == -11 then
                if p.weapon_id ~= 0 or not positive(item.item_id) or item.item_id // 1000000 ~= 1 then
                    p.weapon_id = nil
                    break
                end
                p.weapon_id = math.tointeger(item.item_id)
            end
        end
    end
end

local function gap(p, name, reason)
    p.unknown[name], p.complete = reason, false
    if name ~= "food" and name ~= "missing_groups" then p.safe_to_resume = false end
end

local function add_order(p, order)
    p.complete = false
    p.orders[#p.orders + 1] = order
end

local function ordinary(p, name, id, stack, target, have, low, current_safe, substitute)
    if have == false then return gap(p, name, "quantity_unavailable") end
    have = have or 0
    local usable = have + (substitute or 0)
    local safe = current_safe or usable >= low
    p.roles[name] = { item_id = id, have = usable, target = target, low = low, safe = safe }
    if not safe or (name == "scroll" and have == 10) then p.low = true end
    if not safe and name ~= "food" then p.safe_to_resume = false end
    local order = p.items[id]
    if not order then
        order = { kind = "buy", item_id = id, stack_max = stack, have = have, target = 0, needed = 0, role = name }
        p.items[id] = order
    end
    -- 各栏先扣自身可替代的奖励药，再合并双恢复药的目标。商品原库存只扣一次，仍按原号验收。
    target = math.max(0, target - (substitute or 0))
    order.target = order.target + target
    p.roles[name].missing = math.min(target, math.max(0, order.target - have))
    if not safe then order.needed = math.max(order.needed, low - usable) end
    if order.target > have then
        if not order.count then add_order(p, order) end
        order.count = order.target - have
    end
end

-- 同档药品先取过量恢复较少的，同值固定按物品号，避免候选顺序影响宠物栏。
local function prefer(item, value, priority, best, best_value, best_priority)
    if not best then return true end
    if priority ~= best_priority then return priority > best_priority end
    return value < best_value or (value == best_value and item.item_id < best.item_id)
end

-- 开店后的货单只保留唯一、有正价、普通单件出售的商品。续启不会继承出发时的路线代价。
local function local_goods(shop, live)
    if not shop then return end
    local goods = {}
    for _, id in ipairs(shop.items) do goods[id] = true end
    if not live then return goods end
    local priced = {}
    if live.npc_id ~= shop.npc_id then return priced end
    for _, row in ipairs(live.buy_items or {}) do
        local id = row.item_id
        if goods[id] then
            priced[id] = priced[id] == nil and row.bundle_quantity == 1 and positive(row.unit_price) or false
        end
    end
    return priced
end

local function medicine(p, catalog, c, name, goods, manuals_enabled, has_pet)
    local maximum = c["max_" .. name]
    if not positive(maximum) then return gap(p, name, "maximum_unavailable") end
    local function strength(item)
        if (item.req_level or 0) > c.level then return 0 end
        local r = item.recovery
        return (r[name] or 0) + maximum * (r[name .. "R"] or 0) / 100
    end

    local reward_id = M.reward_potions[name]
    local reward, quantity = catalog.by_id[reward_id], p.counts[reward_id] or 0
    local effect = reward and reward.recovery and not reward.mixed and strength(reward) or 0
    -- 现有奖励药及同效药能补满日常触发时的缺口即可沿用。新买的药仍至少恢复半量。
    local threshold = math.min(50, 100 - defaults["pot_" .. name])
    p.manual_roles[name] = effect > 0 and effect * 100 >= maximum * threshold
    local reward_value = quantity > 0 and p.manual_roles[name] and effect or 0
    local function substitute(item, value)
        if item.item_id ~= reward_id and reward_value >= value then return quantity end
        return 0
    end

    local options = {}
    local current, available, current_value, available_value, current_rank, can_reach
    local fallback, fallback_value = nil, 0
    for _, item in ipairs(catalog.medicines) do
        local id, value = item.item_id, strength(item)
        if has_pet and value > fallback_value and (p.counts[id] or 0) > 0 then
            fallback, fallback_value = id, value
        end
        local standard = value * 2 >= maximum
        if standard or (p.manual_roles[name] and value == effect and p.counts[id] ~= nil) then
            if p.counts[id] == false then return gap(p, name, "quantity_unavailable") end
            local count = p.counts[id] or 0
            local usable = count + substitute(item, value)
            local target = item.stack_max * 4
            local reserved = p.items[id] and p.items[id].target or 0
            local rank = usable >= target + reserved and 2 or (usable * 20 >= target and 1 or 0)
            if count > 0 and prefer(item, value, rank, current, current_value, current_rank) then
                current, current_value, current_rank = item, value, rank
            end
            if standard and catalog.sold[id] then
                options[id] = true
                if not goods or goods[id] then
                    local reachable = (goods or offered(catalog, id)) and 1 or 0
                    if prefer(item, value, reachable, available, available_value, can_reach) then
                        available, available_value, can_reach = item, value, reachable
                    end
                end
            end
        end
    end
    -- 药栏只用当前有货的编号。小药也可让宠物先用，不因此冲抵角色必需的大药。
    p[name .. "_item"] = quantity > 0 and effect > 0 and reward_id or current and current.item_id or fallback
    -- 药栏可能先用奖励药，本店拟购药也可能和实际支撑安全量的库存不同。
    if current then p.current_medicine[current.item_id] = true end
    local safe = current_rank and current_rank > 0
    local prefer_manuals = manuals_enabled and p.manual_roles[name] and ((p.counts[2430033] or 0) > 0 or quantity > 0)
    if safe and (prefer_manuals or current_value * 2 < maximum and not available) then
        local low = (current.stack_max + 4) // 5
        p.roles[name] = {item_id = current.item_id, have = p.counts[current.item_id] + substitute(current, current_value),
            target = low, low = low, safe = true, missing = 0}
        return
    end
    p.medicines[name] = options
    local selected, value = current, current_value
    local sold = current and current_value * 2 >= maximum
        and (goods and goods[current.item_id] or not goods and offered(catalog, current.item_id))
    if available and (not current or (not sold and current_rank < 2)) then
        selected, value = available, available_value
    end
    if not selected or value * 2 < maximum then
        if prefer_manuals or goods and next(options) then p.low = true end
        return gap(p, name, "medicine_unavailable")
    end
    local id, target = selected.item_id, selected.stack_max * 4
    -- 购药候选与仍在用的药可能不同。任何一组实有可替代库存达到安全量即可返程。
    ordinary(p, name, id, selected.stack_max, target, p.counts[id], (target + 19) // 20, safe,
        substitute(selected, value))
end

local function arrows(p, catalog, family, level)
    local function compatible(id)
        local group = id // 1000
        if group ~= family and not (family == 0 and (group == 2060 or group == 2061)) then return false end
        local item = catalog.by_id[id]
        return not item or (item.req_level or 0) <= level
    end
    local chosen, have, sold = nil, 0, false
    for id, count in pairs(p.counts) do
        if compatible(id) then
            if not count then return gap(p, "ammo", "quantity_unavailable") end
            have = have + count
        end
    end
    for id, item in pairs(catalog.by_id) do
        if compatible(id) and positive(item.stack_max) then
            local available = offered(catalog, id)
            if not chosen or (available and not sold) or (available == sold and id < chosen.item_id) then
                chosen, sold = item, available
            end
        end
    end
    if not chosen then return gap(p, "ammo", "arrow_capacity_unavailable") end
    -- 弓、弩各备四组；魔法手套仍按两组混合箭矢计算。交易时按实有容量和余额分批补差。
    local target = (family == 0 and 2 or 4) * chosen.stack_max
    ordinary(p, "ammo", chosen.item_id, chosen.stack_max, target, have, (target + 19) // 20)
end

-- 开发服 ItemInformationProvider.getExtraSlotMaxFromPlayer：基础容量外还要计入精通。
local function capacity(c, item)
    if not item then return end
    if positive(item.stack_max) then return item.stack_max end
    if not positive(item.base_stack_max) or not c.skills or not c.job then return end
    local skill = item.item_id // 10000 == 233 and "5200000" or (c.job // 100 == 14 and "14100000" or "4100000")
    local mastery = c.skills[skill]
    if mastery and positive(mastery.level) then return item.base_stack_max + math.tointeger(mastery.level) * 10 end
    if not mastery and c.skills_complete == true then return item.base_stack_max end
end

local usable = require("lib.ammo").usable

local function rechargeable(p, catalog, c, family)
    local ammo = { family = family, groups = 0, target_groups = 8, have = 0, target = 0 }
    p.roles.ammo = ammo
    for slot, item in pairs(p.slots) do
        local id, quantity = item.item_id, item.quantity
        if id // 10000 == family then
            -- 等级不足也不能把仍持有的组算成缺组，再买一组替代。
            ammo.groups = ammo.groups + 1
        end
        if id // 10000 == family and usable(c.level, id) then
            local max = capacity(c, catalog.by_id[id])
            if not max or not quantity or quantity > max then
                gap(p, "ammo", "group_unavailable")
            else
                ammo.have, ammo.target = ammo.have + quantity, ammo.target + max
                if quantity < max and catalog.by_id[id].recharge_priced == false then
                    -- 例如初学者标：没有 unitPrice，实测原版消费页也不列出。持有量有效，
                    -- 但没有可执行的补充动作，不能为它多买一组或逐店传送找报价。
                    ammo.unpriced = (ammo.unpriced or 0) + 1
                    p.complete = false
                elseif quantity < max then
                    add_order(p, { kind = "recharge", role = "ammo", slot = slot, item_id = id,
                        have = quantity, target = max, count = max - quantity })
                end
            end
        end
    end
    if not p.unknown.ammo then
        ammo.low = math.max(1, (ammo.target + 19) // 20)
        ammo.safe = ammo.have >= ammo.low
        if not ammo.safe then p.low, p.safe_to_resume, p.complete = true, false, false end
    end
    ammo.missing_groups = math.max(0, 8 - ammo.groups)
    if ammo.missing_groups == 0 then return end
    if p.unknown.ammo then return gap(p, "missing_groups", "group_unavailable") end
    local basic
    for id, item in pairs(catalog.by_id) do
        if id // 10000 == family and item.basic == true and offered(catalog, id) and usable(c.level, id)
            and capacity(c, item) and (not basic or id < basic.item_id) then basic = item end
    end
    if not basic then return gap(p, "missing_groups", "basic_group_unavailable") end
    add_order(p, { kind = "buy_group", role = "ammo", item_id = basic.item_id,
        count = ammo.missing_groups, target = capacity(c, basic) })
end

function M.plan(game, catalog, has_pet, shop, live, manuals_enabled)
    local p = { low = false, complete = false, safe_to_resume = false, roles = {}, items = {}, medicines = {}, manual_roles = {},
        orders = {}, unknown = {}, counts = {}, slots = {}, current_medicine = {} }
    p.error = snapshot(game, p)
    if p.error then return p end
    if not catalog.by_id then catalog = M.compile(catalog) end
    p.complete, p.safe_to_resume = true, true
    local c = game.character
    local scroll = catalog.by_id[2030000]
    ordinary(p, "scroll", 2030000, scroll and scroll.stack_max, 20, p.counts[2030000], 10)
    if not positive(c.level) then
        gap(p, "character", "level_unavailable")
    else
        local goods = local_goods(shop, live)
        medicine(p, catalog, c, "hp", goods, manuals_enabled, has_pet)
        medicine(p, catalog, c, "mp", goods, manuals_enabled, has_pet)
        if not p.weapon_id then
            gap(p, "ammo", "weapon_unavailable")
        else
            local weapon = p.weapon_id // 10000
            if p.weapon_id == 1472063 then
                arrows(p, catalog, 0, c.level) -- 魔法手套使用弓矢或弩矢。
            elseif weapon == 145 or weapon == 146 then
                arrows(p, catalog, weapon == 145 and 2060 or 2061, c.level)
            elseif weapon == 147 or weapon == 149 then
                rechargeable(p, catalog, c, weapon == 147 and 207 or 233)
            end
        end
    end
    if has_pet == true and positive(catalog.food_id) then
        local food = catalog.by_id[catalog.food_id]
        ordinary(p, "food", catalog.food_id, food and food.stack_max, 200, p.counts[catalog.food_id], 10)
    elseif has_pet ~= false then
        gap(p, "food", "pet_or_food_unavailable")
    end
    return p
end

return M
