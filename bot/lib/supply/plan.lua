-- 只盘点，不操作客户端。主动监测和显式补给共用同一张差额清单。
local M = {}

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
            if item.recovery and positive(item.stack_max) then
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

local function ordinary(p, name, id, stack, target, have, low, current_safe)
    if have == false then return gap(p, name, "quantity_unavailable") end
    have = have or 0
    local safe = current_safe or have >= low
    p.roles[name] = { item_id = id, have = have, target = target, low = low, safe = safe }
    if not safe or (name == "scroll" and have == 10) then p.low = true end
    if not safe and name ~= "food" then p.safe_to_resume = false end
    local order = p.items[id]
    if not order then
        order = { kind = "buy", item_id = id, stack_max = stack, have = have, target = 0, needed = 0, role = name }
        p.items[id] = order
    end
    -- 同一瓶兼作红蓝药时先合并目标、再扣一次库存。安全线仍按每一栏检查。
    order.target = order.target + target
    p.roles[name].missing = math.min(target, math.max(0, order.target - have))
    if not safe then order.needed = math.max(order.needed, low - have) end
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

local function medicine(p, catalog, c, name, goods)
    local maximum = c["max_" .. name]
    if not positive(maximum) then return gap(p, name, "maximum_unavailable") end
    local options = {}
    local current, available, current_value, available_value, current_rank, can_reach
    for _, item in ipairs(catalog.medicines) do
        local id, r = item.item_id, item.recovery
        local value = (r[name] or 0) + maximum * (r[name .. "R"] or 0) / 100
        if value * 2 >= maximum and (item.req_level or 0) <= c.level then
            if p.counts[id] == false then return gap(p, name, "quantity_unavailable") end
            local count = p.counts[id] or 0
            local target = item.stack_max * 4
            local reserved = p.items[id] and p.items[id].target or 0
            local rank = count >= target + reserved and 2 or (count * 20 >= target and 1 or 0)
            if count > 0 and prefer(item, value, rank, current, current_value, current_rank) then
                current, current_value, current_rank = item, value, rank
            end
            if catalog.sold[id] then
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
    p[name .. "_item"] = current and current.item_id
    p.medicines[name] = options
    local selected = current
    local sold = current and (goods and goods[current.item_id] or not goods and offered(catalog, current.item_id))
    if not current or (not sold and current_rank < 2) then
        selected = available or current
    end
    if not selected then
        if goods and next(options) then p.low = true end
        return gap(p, name, "medicine_unavailable")
    end
    local id, target = selected.item_id, selected.stack_max * 4
    -- 购药候选与仍在用的药可能不同。此时低库存和返程只看实际可用的那一种。
    local safe = current_rank and current_rank > 0
    ordinary(p, name, id, selected.stack_max, target, p.counts[id], (target + 19) // 20, safe)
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

-- 与 RangedAttackHandler 对齐：等级不足的组不是可用余量。
local function usable(c, id)
    if id == 2070007 or id == 2070018 or id == 2331000 or id == 2332000 then return c.level >= 70 end
    if id == 2070016 then return c.level >= 50 end
    return id // 10000 ~= 233 or c.level >= (id % 10) * 20 + 10
end

local function rechargeable(p, catalog, c, family)
    local ammo = { family = family, groups = 0, target_groups = 8, have = 0, target = 0 }
    p.roles.ammo = ammo
    for slot, item in pairs(p.slots) do
        local id, quantity = item.item_id, item.quantity
        if id // 10000 == family then
            -- 等级不足也不能把仍持有的组算成缺组，再买一组替代。
            ammo.groups = ammo.groups + 1
        end
        if id // 10000 == family and usable(c, id) then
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
        if id // 10000 == family and item.basic == true and offered(catalog, id) and usable(c, id)
            and capacity(c, item) and (not basic or id < basic.item_id) then basic = item end
    end
    if not basic then return gap(p, "missing_groups", "basic_group_unavailable") end
    add_order(p, { kind = "buy_group", role = "ammo", item_id = basic.item_id,
        count = ammo.missing_groups, target = capacity(c, basic) })
end

function M.plan(game, catalog, has_pet, shop, live)
    local p = { low = false, complete = false, safe_to_resume = false, roles = {}, items = {}, medicines = {},
        orders = {}, unknown = {}, counts = {}, slots = {} }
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
        medicine(p, catalog, c, "hp", goods)
        medicine(p, catalog, c, "mp", goods)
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
