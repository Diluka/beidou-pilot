-- 清包和购装共用普通商店行程。装备优劣只由 lib.equipment 判断；这里处理库存、报价和交接。
local equipment = require("lib.equipment")
local config = require("lib.config")
local condition_items = require("lib.agent.condition_items")
local receipt = require("lib.profession.growth_receipt")
local M = {}

local permissions = {
    shop_buy = "restock", shop_buy_group = "restock", shop_recharge = "restock",
    shop_sell = "sell_items", shop_sell_equipment = "sell_equipment", shop_buy_equipment = "buy_equipment",
}

-- 选货与真正提交可能隔着多拍放键。只拦截新交易，不拦截关店和已派发交易的核验。
function M.allowed(root, kind)
    local key = permissions[kind]
    return not key or config.enabled(root, key)
end

local protected = {
    [4000003] = true, [4000004] = true, [4000008] = true, [4000010] = true, [4000016] = true, [4161001] = true,
}
local flags = {"quest", "questItem", "cash", "tradeBlock", "notSale", "only", "onlyEquip", "expireOnLogout",
    "timeLimited", "accountSharable", "setItemID", "superiorEqp", "mcType"}

local function ordinary(item)
    if not item or not item.info or not item.info.known then return false end
    for _, key in ipairs(flags) do
        if item.info[key] and item.info[key] ~= 0 then return false end
    end
    return true
end

local function eligible(policy, row, evaluation)
    local id, kind, n = row.item_id, row.inventory_type, row.quantity
    if not id or id // 1000000 ~= kind or not n or n < 1 or n > 1000 or n % 1 ~= 0 then return end
    if protected[id] or (id >= 4030000 and id < 4100000) then return end
    local facts = policy.items[id]
    if not ordinary(facts) then return end
    local sale = {kind = "shop_sell", item_id = id, slot = row.slot, count = n}
    if kind == 1 then
        local guard = evaluation and evaluation.sales[row.slot]
        local template = facts.equipment
        if not guard or n ~= 1 or not template or not template.facts_complete
            or template.destination_slot ~= guard.dominator_slot or policy.reserved[guard.subject_fingerprint] then return end
        for key, value in pairs(guard.requirements) do
            if template.requirements[key] ~= value then return end
        end
        sale.kind, sale.subject_fingerprint = "shop_sell_equipment", guard.subject_fingerprint
        sale.dominator_slot, sale.dominator_fingerprint = guard.dominator_slot, guard.dominator_fingerprint
        if guard.proof then return sale, guard.proof end
    elseif kind == 2 then
        local spec = facts.spec
        if id // 10000 < 200 or id // 10000 > 202 or condition_items.reserved(id) or not spec or not spec.stat
            or spec.hp or spec.mp or spec.hpR or spec.mpR or spec.moveTo or spec.buff or spec.special or spec.other then return end
    elseif kind ~= 4 then return end
    if next(policy.item_ids) and not policy.item_ids[id] then return end
    return sale
end

-- 每次只使用本拍槽位。已消费的数量、收入及一次购装机会随本轮 job 跨会话传递。
function M.plan(self, game, p, job)
    p.sales, p.pressure, p.can_buy_equipment, p.evaluation, p.refresh_gear = nil, nil, nil, nil, nil
    local policy = self.catalog.commerce
    if not policy then return end
    local report, inventory = self.report, game.inventory
    local free, slots = {}, {}
    for _, kind in ipairs({1, 2, 4}) do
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
    report.equip_free, report.etc_free, report.consume_free = free[1], free[4], free[2]
    report.commerce_error = policy.blocked or self.trade_error
    report.cleanup_candidates = 0
    if report.commerce_error or not p.mesos then return end
    local sell_items = config.enabled(self.root, "sell_items")
    local sell_equipment = config.enabled(self.root, "sell_equipment")
    local buy_equipment = config.enabled(self.root, "buy_equipment")
    local evaluation = (sell_equipment or buy_equipment) and equipment.inspect(self.gear.state, game) or nil
    local sales, pressure = {}, {}
    for _, row in ipairs(inventory.items) do
        local kind = row.inventory_type
        if free[kind] and self.catalog.accepts[kind] and (kind == 1 and sell_equipment or kind ~= 1 and sell_items) then
            local sale, proof = eligible(policy, row, evaluation)
            -- 本次启动后新拾取的装备还没有 IMG 用途标记。仅在该栏紧张、实例已确认为淘汰件时
            -- 允许去店刷新目录；没有静态复核绝不形成出售请求。
            local guard = kind == 1 and evaluation and evaluation.sales[row.slot]
            local refresh = guard and not policy.items[row.item_id] and not policy.reserved[guard.subject_fingerprint]
                and (guard.proof or not next(policy.item_ids) or policy.item_ids[row.item_id])
            -- 预警按整轮额度和当前槽位生成，不随本轮剩余额度变化，避免关店后立即再出发。
            if free[kind] <= 3 and (refresh or sale and (proof or sale.count <= policy.max_count)) then
                pressure[#pressure + 1] = ("%d:%d:%d"):format(kind, row.slot, row.item_id)
                if refresh and not (job and job.gear_checked) then p.refresh_gear = true end
            end
            local rejected = job and job.rejected_sales and job.rejected_sales:find(("|%d:%d|"):format(kind, row.slot), 1, true)
            if sale and not rejected and not (job and job.sales_done) and (proof or (sale.count + (job and job.sold or 0) <= policy.max_count
                and (job and job.proceeds or 0) < policy.max_proceeds)) then
                sales[#sales + 1] = {op = sale, proof = proof, category = kind}
            end
        end
    end
    report.cleanup_candidates = #sales
    p.sales, p.evaluation = sales, evaluation
    if #pressure > 0 then p.pressure = table.concat(pressure, ",") end
    if buy_equipment and evaluation and free[1] and free[1] > 0 and p.safe_to_resume and job and not job.purchase_attempted
        and policy.equipment_max_cost > 0 and p.mesos > policy.equipment_mesos_reserve then
        p.can_buy_equipment = true
    end
end

local function upgrade(p, shop, policy, live)
    if not p.can_buy_equipment or not shop.equipment or #shop.equipment == 0 then return end
    local offers, prices = {}, {}
    if live then
        for _, row in ipairs(live.buy_items) do
            local item = policy.items[row.item_id]
            local compatible = item and item.equipment and row.body_slots and #row.body_slots == 1
                and row.body_slots[1] == item.equipment.destination_slot
            if prices[row.item_id] ~= nil then prices[row.item_id] = false
            else prices[row.item_id] = compatible and row.bundle_quantity == 1 and row.unit_price or false end
        end
    end
    for _, id in ipairs(shop.equipment) do
        local price = prices[id]
        local item = policy.items[id]
        if ordinary(item) and item.equipment and (not live or (price and price > 0
            and price <= policy.equipment_max_cost and p.mesos - price >= policy.equipment_mesos_reserve)) then
            offers[#offers + 1] = item
        end
    end
    local chosen = equipment.purchase(p.evaluation, offers)
    if chosen then
        return {kind = "shop_buy_equipment", item_id = chosen.item_id, npc_id = shop.npc_id,
            unit_price = prices[chosen.item_id], destination_slot = chosen.destination_slot,
            current_fingerprint = chosen.current_fingerprint, mesos_reserve = policy.equipment_mesos_reserve}
    end
end

local function accepted(self, p, shop)
    for _, sale in ipairs(p.sales or {}) do
        if (not shop or shop.accepts and shop.accepts[sale.category]) and M.allowed(self.root, sale.op.kind) then
            return sale
        end
    end
end

function M.needs_shop(self, p)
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
        return seller, sale and permissions[sale.op.kind] or "sell_equipment"
    end
    if supplies then return supplies, "restock" end
    if buyer then return buyer, "buy_equipment" end
end

function M.order(self, shop, buying)
    local job, live, p = self.job, self.live, self.stock
    if not p.sales or self.trade_error or job.close or job.purchased_ref or live.busy ~= false
        or live.open ~= true or live.npc_id ~= shop.npc_id or shop.map_id ~= p.map_id then return end
    local policy = self.catalog.commerce
    if buying then
        if config.enabled(self.root, "buy_equipment") then return upgrade(p, shop, policy, live) end
        return
    end
    local sale = accepted(self, p, shop)
    if not sale then return end
    job.sale_proof = sale.proof
    local op = sale.op
    op.npc_id, op.max_proceeds = shop.npc_id, sale.proof and 0xffffffff or policy.max_proceeds - (job.proceeds or 0)
    return op
end

function M.clear(self)
    local ok, reason = receipt.clear(self.trade_path)
    if not ok then self.trade_error = reason; return reason end
    self.trade_fence = nil
end

-- 无论是否需要交接，先记下本笔，再允许提交。未核对的交易不能被下一轮当成新订单。
function M.stage(self, context, op, quantity)
    if not M.allowed(self.root, op.kind) then return "management_disabled" end
    local fence = {session = context.tick.script_id, character = context.game.character.id,
        operation = op, mesos = self.stock.mesos, proof = self.job.sale_proof, quantity = quantity,
        map_id = context.game.world.map_id, scene_generation = context.game.world.scene_generation,
        started = quantity and context.tick.time}
    local ok, reason = receipt.record(self.trade_path, fence)
    if not ok then self.trade_error = reason; return reason end
    self.trade_fence = fence
end

function M.confirm(self, context, response)
    local fence, job = self.trade_fence, self.job
    local op, result = response.operation, response.result
    if not fence or fence.session ~= response.previous_session or fence.character ~= response.character_id then
        return "trade_receipt_mismatch"
    end
    for key, value in pairs(fence.operation) do
        if op[key] ~= value then return "trade_receipt_mismatch" end
    end
    local buying = op.kind == "shop_buy_equipment"
    if buying then job.purchase_attempted = true end
    if not result.ok then
        if result.status ~= "rejected" then return "trade_unconfirmed" end
        if not buying and result.reason == "shop_sell_proceeds_limit" then
            -- 已重验但超过本轮收入上限，仅跳过这一槽。其他现场变化停止本轮出售。
            job.rejected_sales = (job.rejected_sales or "") .. ("|%d:%d|"):format(op.item_id // 1000000, op.slot)
        else
            job.sales_done = true
        end
        job.sale_proof = nil
        self.report.trade_rejected = result.reason
        return M.clear(self)
    end
    local inventory, wallet = context.game.inventory, self.stock.mesos
    if buying then
        if wallet ~= fence.mesos - op.unit_price then return "wallet_unconfirmed" end
        for _, row in ipairs(inventory.items) do
            if row.slot == result.slot and row.item_id == op.item_id and row.equipment
                and row.equipment.instance_fingerprint == result.fingerprint and row.equipment.object_ref == result.object_ref then
                job.purchased_ref, job.close = result.object_ref, true
                job.purchased = op.item_id
                return
            end
        end
        return "purchase_unconfirmed"
    end
    if not result.proceeds or result.proceeds < 0 or result.proceeds > op.max_proceeds
        or wallet ~= fence.mesos + result.proceeds then return "wallet_unconfirmed" end
    for _, row in ipairs(inventory.items) do
        if row.inventory_type == op.item_id // 1000000 and row.slot == op.slot then return "sale_unconfirmed" end
    end
    if fence.proof then
        local ok, reason = equipment.sold(self.gear.state, fence.proof)
        if not ok then return reason or "sale_proof_unconfirmed" end
        job.proofs = (job.proofs or 0) + 1
    else
        job.sold = (job.sold or 0) + op.count
        job.proceeds = (job.proceeds or 0) + result.proceeds
    end
    job.sale_proof = nil
    return M.clear(self)
end

function M.finish_purchase(self)
    if not self.trade_fence or self.trade_fence.operation.kind ~= "shop_buy_equipment" then
        return "purchase_receipt_mismatch"
    end
    self.job.purchased_ref = nil
    return M.clear(self)
end

return M
