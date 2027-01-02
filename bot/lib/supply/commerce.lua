-- 清包和购装共用普通商店行程。装备优劣只由 lib.equipment 判断；这里处理库存、报价和交接。
local equipment = require("lib.equipment")
local config = require("lib.config")
local cleanup = require("lib.supply.cleanup")
local trade = require("lib.trade")
local restock = require("lib.supply.restock")
local M = {}

-- 同一目录可能包含多个职业的货单，不能把最高一档预算用在每件武器上。
local starter_prices = { [1332007] = 1000, [1372005] = 2000, [1492000] = 3000 }

function M.purchase_allowed(root, job, item_id)
    return not starter_prices[item_id] or config.enabled(root, "equip") and equipment.starter_weapon(root, job) == item_id
end

local function equipment_reserve(p, policy)
    return math.max(policy.equipment_mesos_reserve, p.return_fare or 0)
end

local function eligible(policy, row, evaluation, p, keep)
    local id, kind, n = row.item_id, row.inventory_type, row.quantity
    if not id or id // 1000000 ~= kind or not n or n < 1 or n % 1 ~= 0 then return end
    local facts = policy.items[id]
    if cleanup.protected(id) or not cleanup.ordinary(facts, id) then return end
    if n > ((facts.info.ammo or facts.info.arrow) and 32767 or 1000) then return end
    local sale = {kind = "shop_sell", item_id = id, slot = row.slot, count = n}
    if kind == 1 then
        local guard = evaluation and evaluation.sales[row.slot]
        local template = facts.equipment
        if not guard or n ~= 1 or not template or not template.facts_complete or guard.item_id ~= id
            or policy.reserved[guard.subject_fingerprint] then return end
        for key, value in pairs(guard.requirements) do
            if template.requirements[key] ~= value then return end
        end
        sale.subject_fingerprint = guard.subject_fingerprint
        if guard.incompatible then
            local item = evaluation.bag[row.slot]
            -- 目录必须给出唯一部位；实物有可穿部位时才比对，不能反向用目录补出可穿部位。
            local dest = template.destination_slot
            if not dest or dest < -19 or dest > -1 or item.destination_slot and dest ~= item.destination_slot
                or template.remaining_upgrade_slots ~= item.remaining_upgrade_slots then return end
            sale.kind = "shop_sell_incompatible"
        else
            if template.destination_slot ~= guard.dominator_slot then return end
            sale.kind = "shop_sell_equipment"
            sale.dominator_slot, sale.dominator_fingerprint = guard.dominator_slot, guard.dominator_fingerprint
            if guard.proof then return sale, guard.proof end
        end
    elseif not cleanup.surplus(row, facts, p, keep) then return
    elseif facts.info.ammo then sale.kind = "shop_sell_ammo_group" end
    if next(policy.item_ids) and not policy.item_ids[id] then return end
    return sale
end

-- 每次只使用本拍槽位。已消费的数量、收入及一次购装机会随本轮 job 跨会话传递。
function M.plan(self, game, p, job)
    p.sales, p.pressure, p.can_buy_equipment, p.evaluation, p.refresh_gear = nil, nil, nil, nil, nil
    p.consume_cleanup, p.weapon_shop, p.weapon_in_bag = nil, nil, nil
    p.weapon_issue = nil
    p.full_cleanup = nil
    self.report.weapon = p.weapon_id
    self.report.loadout = nil
    local policy = self.catalog.commerce
    if not policy then return end
    local report, inventory = self.report, game.inventory
    local free, slots = {}, {}
    for kind = 1, 4 do
        local capacity = inventory.capacities[tostring(kind)]
        if capacity and capacity > 0 then free[kind], slots[kind] = capacity, {} end
    end
    for _, row in ipairs(inventory.items) do
        local kind, slot = math.tointeger(row.inventory_type), row.slot
        if free[kind] then
            if not slot or slot < 1 or slot > inventory.capacities[tostring(kind)] or slots[kind][slot] then
                free[kind] = nil
            else
                slots[kind][slot], free[kind] = true, free[kind] - 1
            end
        end
    end
    report.equip_free, report.consume_free, report.setup_free, report.etc_free = free[1], free[2], free[3], free[4]
    report.commerce_error = policy.blocked or self.trade_error
    report.cleanup_candidates = 0
    if report.commerce_error then return end
    local sell_items = config.enabled(self.root, "sell_items")
    local sell_equipment = config.enabled(self.root, "sell_equipment")
    local buy_equipment = config.enabled(self.root, "buy_equipment")
    local equip = config.enabled(self.root, "equip")
    local evaluation
    if sell_equipment or buy_equipment or equip then
        evaluation, p.weapon_issue = equipment.inspect(self.gear.state, game)
    end
    p.job = game.character.job
    local keep = sell_items and cleanup.reserve(game, policy)
    local sales, pressure, later, consume = {}, {}, {}, {}
    for _, row in ipairs(inventory.items) do
        local kind = row.inventory_type
        if free[kind] and self.catalog.accepts[kind] and (kind == 1 and sell_equipment or kind ~= 1 and sell_items) then
            local sale, proof = eligible(policy, row, evaluation, p, keep)
            if sale and job and job.restocked_ids and job.restocked_ids[("%d"):format(row.item_id)] then sale = nil end
            local ammo_proceeds
            if sale and sale.kind == "shop_sell_ammo_group" then
                ammo_proceeds = trade.ammo_proceeds(policy.items[sale.item_id].info, sale.count)
            end
            local proceeds = ammo_proceeds or 0
            if proceeds > policy.max_proceeds then sale = nil end
            -- 新拾取的淘汰件需要在开店交接时刷新静态资料。补给已经开始时不必等到满包，
            -- 平时仍只在该栏紧张时出发。没有静态复核绝不形成出售请求。
            local guard = kind == 1 and evaluation and evaluation.sales[row.slot]
            local refresh = guard and not policy.items[row.item_id] and not cleanup.protected(row.item_id)
                and not policy.reserved[guard.subject_fingerprint]
                and (guard.proof or not next(policy.item_ids) or policy.item_ids[row.item_id])
            -- 预警按整轮额度和当前槽位生成，不随本轮剩余额度变化，避免关店后立即再出发。
            if refresh or sale and (proof or sale.count <= policy.max_count) then
                local key = ("%d:%d:%d"):format(kind, row.slot, row.item_id)
                -- 开书还要给三种药留空间；即使未达到日常预警线，也可能先要清理消耗栏。
                if kind == 2 then consume[#consume + 1] = key end
                -- 缺钱包时仍标记可腾格物品，避免误付费扩格；等有对账基线才出发卖货。
                if p.mesos and refresh and (not job or not job.gear_checked) and (job or free[kind] <= 3) then
                    p.refresh_gear = true
                end
                if p.mesos and free[kind] <= 3 then
                    pressure[#pressure + 1] = key
                    if free[kind] == 0 then p.full_cleanup = true end
                end
            end
            local rejected = job and job.rejected_sales and job.rejected_sales:find(("|%d:%d|"):format(kind, row.slot), 1, true)
            if sale and not rejected and not (job and job.sales_done) and (proof or (sale.count + (job and job.sold or 0)
                + (job and job.discarded or 0) <= policy.max_count
                and (job and job.proceeds or 0) + math.max(1, proceeds) <= policy.max_proceeds)) then
                -- 优先把本轮额度用在紧张的栏位，不让宽裕栏的杂物挤掉清包机会。
                local list = free[kind] <= 3 and sales or later
                list[#list + 1] = {op = sale, proof = proof, category = kind, ammo_proceeds = ammo_proceeds}
            end
        end
    end
    for _, entry in ipairs(later) do sales[#sales + 1] = entry end
    report.cleanup_candidates = #sales
    p.sales, p.evaluation = p.mesos and sales, evaluation
    if #pressure > 0 then p.pressure = table.concat(pressure, ",") end
    if #consume > 0 then p.consume_cleanup = table.concat(consume, ",") end
    if not evaluation then return end
    -- 登录、转职交接和日常巡检都以实装为准，不依赖正在狩猎或药品预警。
    local id, profile = evaluation.starter_weapon, game.character.attack_profile
    local kind = profile and profile.weapon_id == p.weapon_id and p.weapon_id and p.weapon_id // 10000
    if evaluation.weapon_in_bag then
        report.loadout = "weapon_in_bag"
        -- 只在确实没有安全落点时发起整备。查路期间主控会报告忙，仍按本趟意图复核实物和权限。
        if equip and config.enabled(self.root, "travel") and (report.equipment_reason == "unsafe_position"
            or job and job.equip_trip) then
            p.weapon_in_bag = evaluation.weapon_in_bag
            if job then job.equip_trip = true end
        end
    elseif id then
        report.loadout = "weapon_missing"
    elseif kind == 149 then
        report.loadout = p.roles.ammo and p.roles.ammo.safe and "ready" or "check_ammo"
    elseif kind == 133 or (kind == 137 or kind == 138) and evaluation.weapon_ready then
        report.loadout = "ready"
    end
    if not p.mesos or job and job.purchase_attempted then return end
    if not buy_equipment then p.weapon_issue = "weapon_disabled"; return end
    if policy.equipment_max_cost <= 0 then p.weapon_issue = "weapon_budget"; return end
    if not free[1] or free[1] < 1 then p.weapon_issue = "weapon_no_space"; return end
    if not p.safe_to_resume then p.weapon_issue = "weapon_unsafe_stock"; return end
    local budget = p.mesos - equipment_reserve(p, policy)
    if job and not policy.starter_weapon and budget > 0 then
        p.can_buy_equipment = true
    end
    if not equip then p.weapon_issue = "weapon_disabled"; return end
    if not id then p.weapon_issue = "weapon_need_changed"; return end
    -- 无报价时不为预算不足的武器专程出发；已进店则按本拍实际报价核对两道上限和保留额。
    if not self.live and math.min(policy.equipment_max_cost, budget) < starter_prices[id] then
        p.weapon_issue = "weapon_budget"
        return
    end
    local item = policy.items[id]
    if not cleanup.ordinary(item) then p.weapon_issue = "weapon_catalog_unavailable"; return end
    if not equipment.need(evaluation, {item}) then p.weapon_issue = "weapon_not_wearable"; return end
    for _, shop in ipairs(self.catalog.shops) do
        for _, offer in ipairs(shop.equipment or {}) do
            if offer == id and (shop.map_id == p.map_id or config.enabled(self.root, "travel")) then
                p.weapon_shop, p.can_buy_equipment = shop, true
                report.loadout = "buy_weapon"
                return
            end
        end
    end
end

local function equipment_price(row, item, limit, budget)
    if row == false then return nil, "weapon_quote_ambiguous" end
    if not row then return nil, "weapon_quote_missing" end
    local slots = row.body_slots
    if not slots or #slots ~= 1 or slots[1] ~= item.equipment.destination_slot then
        return nil, "weapon_slot_mismatch"
    end
    local price, reason = trade.unit_price(row)
    if not price then return nil, reason end
    if price > limit then return nil, "weapon_price_limit" end
    if price > budget then return nil, "weapon_budget" end
    return price
end

local function upgrade(p, shop, policy, live)
    if not p.can_buy_equipment or not shop.equipment or #shop.equipment == 0 then return end
    local reserve = equipment_reserve(p, policy)
    local offers, prices, issue = {}, {}, nil
    local rows = live and trade.listing(live)
    for _, id in ipairs(shop.equipment) do
        local item = policy.items[id]
        local limit = starter_prices[id]
        local allowed = limit and shop == p.weapon_shop and id == p.evaluation.starter_weapon
            or not limit and not policy.starter_weapon
        if allowed and cleanup.ordinary(item) and item.equipment then
            if rows then
                local cap = math.min(limit or math.maxinteger, policy.equipment_max_cost)
                local price, reason = equipment_price(rows[id], item, cap, p.mesos - reserve)
                prices[id] = price
                if limit then issue = reason end
            end
            if not live or prices[id] then offers[#offers + 1] = item end
        end
    end
    local chosen = equipment.need(p.evaluation, offers)
    if chosen then
        return {kind = "shop_buy_equipment", item_id = chosen.item_id, npc_id = shop.npc_id,
            unit_price = prices[chosen.item_id], destination_slot = chosen.destination_slot,
            current_fingerprint = chosen.current_fingerprint, mesos_reserve = reserve}
    end
    return nil, issue
end

local function accepted(self, p, shop)
    for _, sale in ipairs(p.sales or {}) do
        if (not shop or shop.accepts and shop.accepts[sale.category]) and trade.allowed(self.root, sale.op.kind) then
            return sale
        end
    end
end

function M.needs_shop(self, p)
    if p.weapon_in_bag then return true end
    if p.refresh_gear and config.enabled(self.root, "sell_equipment") or accepted(self, p) then return true end
    if p.can_buy_equipment and config.enabled(self.root, "buy_equipment") then
        for _, shop in ipairs(self.catalog.shops) do
            if not self.cycle.skipped[shop.map_id .. ":" .. shop.npc_id] and upgrade(p, shop, self.catalog.commerce) then
                return true
            end
        end
    end
    return false
end

-- 优先使用补给选中的同一窗口；仅清包或授权购装时也能选到普通装备店。
function M.choose(self, p, supplies)
    if supplies and not config.enabled(self.root, "restock") then supplies = nil end
    -- 先换枪，才能在同一轮按新武器购买子弹，避免提前访问并跳过唯一的弹药商店。
    local vendor = p.weapon_shop
    if vendor and vendor.reachable and not self.cycle.skipped[vendor.map_id .. ":" .. vendor.npc_id] then
        return vendor, "buy_equipment"
    end
    if p.weapon_in_bag then
        local closest
        local stores = p.weapon_in_bag // 10000 == 149 and self.catalog.sold[2330000] or self.catalog.shops
        for _, shop in ipairs(stores) do
            if shop.reachable and not self.cycle.skipped[shop.map_id .. ":" .. shop.npc_id]
                and (not closest or shop.cost < closest.cost) then closest = shop end
        end
        if closest then return closest, "equip" end
    end
    if supplies and (not p.pressure or accepted(self, p, supplies)) then return supplies, "restock" end
    if not p.sales then return end
    local refresh = p.refresh_gear and config.enabled(self.root, "sell_equipment")
    local buying = not supplies and p.can_buy_equipment and config.enabled(self.root, "buy_equipment")
    local seller, buyer
    for _, shop in ipairs(self.catalog.shops) do
        if shop.reachable and not self.cycle.skipped[shop.map_id .. ":" .. shop.npc_id] then
            if (not seller or shop.cost < seller.cost) and (accepted(self, p, shop) or refresh and shop.accepts[1]) then
                seller = shop
            end
            if buying and (not buyer or shop.cost < buyer.cost) and upgrade(p, shop, self.catalog.commerce) then
                buyer = shop
            end
        end
    end
    if buyer and seller and buyer.cost <= seller.cost and accepted(self, p, buyer) then seller = buyer end
    if seller then
        local sale = accepted(self, p, seller)
        return seller, sale and trade.permission(sale.op.kind) or "sell_equipment"
    end
    if supplies then return supplies, "restock" end
    if buyer then return buyer, "buy_equipment" end
end

function M.order(self, shop, buying, view)
    local job, live, p = self.job, view or self.live, self.stock
    if self.trade_error or job.close or job.purchased_ref or live.busy ~= false
        or live.open ~= true or live.npc_id ~= shop.npc_id or shop.map_id ~= p.map_id then return end
    local policy = self.catalog.commerce
    if buying then
        local order, reason
        if p.sales and config.enabled(self.root, "buy_equipment") then order, reason = upgrade(p, shop, policy, live) end
        if job.weapon_target and not job.purchase_attempted then
            -- 选定武器店后目标随本轮跨店传递，后续药店不能覆盖首次未形成订单的原因。
            if order and order.item_id == job.weapon_target or p.evaluation and p.evaluation.weapon_ready then
                job.weapon_issue = nil
            elseif not job.weapon_issue then
                job.weapon_issue = reason or self.report.commerce_error or p.weapon_issue or "weapon_offer_unavailable"
            end
        end
        return order
    end
    if not p.sales then return end
    local sale = accepted(self, p, shop)
    if not sale then return end
    local op = sale.op
    op.npc_id, op.max_proceeds = shop.npc_id, sale.proof and 0xffffffff or policy.max_proceeds - (job.proceeds or 0)
    return op, sale
end

function M.confirm_purchase(self, context, response)
    local job, result = self.job, response.result
    local reason = trade.confirm_purchase(self.trade_fence, response, self.stock.mesos, context.game.inventory)
    if reason == "trade_receipt_mismatch" then return reason end
    job.purchase_attempted = true
    if reason then return reason end
    if not result.ok then
        job.sales_done = true
        self.report.trade_rejected = result.reason
        return trade.clear(self)
    end
    job.purchased_ref, job.close = result.object_ref, true
    job.purchased = response.operation.item_id
end

-- 买卖结果已由交易层核实。记账或核销失败时返回原因，保留凭证。
function M.settle(self, result)
    local fence, job = self.trade_fence, self.job
    local op = fence.operation
    if op.kind == "shop_buy" then
        if result.ok then
            local ok, why = restock.confirm(self.cycle, self.stock)
            if not ok then return why end
            -- 关店后会改用全图货单重新选药。本轮已买到的替代品不能又变成待售杂物。
            job.restocked_ids = job.restocked_ids or {}
            job.restocked_ids[tostring(op.item_id)] = true
        else
            restock.reject(self.cycle, result.reason)
            job.close = true
        end
    elseif not result.ok then
        if result.reason == "shop_sell_proceeds_limit" or result.reason == "shop_sell_item_changed" then
            -- 原生明确未派发：超额或没有匹配收购行仅跳过该槽。其他现场变化停止本轮出售。
            job.rejected_sales = (job.rejected_sales or "") .. ("|%d:%d|"):format(op.item_id // 1000000, op.slot)
        else
            job.sales_done = true
        end
        self.report.trade_rejected = result.reason
    elseif fence.proof then
        local ok, reason = equipment.sold(self.gear.state, fence.proof)
        if not ok then return reason or "sale_proof_unconfirmed" end
        job.proofs = (job.proofs or 0) + 1
    else
        job.sold = (job.sold or 0) + op.count
        job.proceeds = (job.proceeds or 0) + result.proceeds
    end
    if result.proceeds then job.sold_slots = (job.sold_slots or 0) + 1 end
end

function M.finish_purchase(self)
    if not self.trade_fence or self.trade_fence.operation.kind ~= "shop_buy_equipment" then
        return "purchase_receipt_mismatch"
    end
    return trade.clear(self)
end

return M
