-- 一次只提交一笔。调用方提供当前窗口、库存与意图，在确认后记账；未决凭证不能重放。
local config = require("lib.config")
local receipt = require("lib.profession.growth_receipt")
local M = {}

local permissions = {
    shop_buy = "restock", shop_buy_group = "restock", shop_recharge = "restock",
    shop_sell = "sell_items", shop_sell_equipment = "sell_equipment", shop_sell_incompatible = "sell_equipment",
    shop_sell_ammo_group = "sell_items", drop_item = "sell_items",
    shop_buy_equipment = "buy_equipment",
}

function M.permission(kind)
    return permissions[kind]
end

-- 选货与真正提交可能隔着多拍放键。只拦截新交易，不拦截关店和已派发交易的核验。
function M.allowed(root, kind)
    local key = permissions[kind]
    return not key or config.enabled(root, key)
end

function M.restore(self, response)
    self.trade_path = self.root .. "/agent-trade.receipt.lua"
    self.trade_fence, self.trade_error = receipt.load(self.trade_path)
    if self.trade_fence and not (response and (response.previous_session == self.trade_fence.session
        or response.resume.purchased_ref and response.operation.kind == "shop_close"
            and self.trade_fence.operation.kind == "shop_buy_equipment")) then
        self.trade_error = "trade_unconfirmed"
    end
end

function M.clear(self)
    local ok, reason = receipt.clear(self.trade_path)
    if not ok then self.trade_error = reason; return reason end
    self.trade_fence = nil
end

-- 无论是否需要交接，先记下本笔，再允许提交。未核对的交易不能被下一轮当成新订单。
function M.stage(self, context, op, quantity, sale)
    if not M.allowed(self.root, op.kind) then return "management_disabled" end
    local fence = {session = context.tick.script_id, character = context.game.character.id,
        operation = op, mesos = self.stock.mesos, quantity = quantity,
        proof = sale and sale.proof, ammo_proceeds = sale and sale.ammo_proceeds,
        map_id = context.game.world.map_id, scene_generation = context.game.world.scene_generation,
        started = quantity and context.tick.time}
    local ok, reason = receipt.record(self.trade_path, fence)
    if not ok then self.trade_error = reason; return reason end
    self.trade_fence = fence
end

-- 不把上一拍的 game 代理带到下一拍。充值报价由宿主按原槽核验，普通货单看本拍。
function M.window(self, ctx, live)
    local shop = ctx.game.shop
    live = live or self.live
    -- 整份窗口链未读到时没有换店证据。已读到关窗、异店、异页或歧义窗口则立即停止。
    if not shop or shop.status == "unavailable" then return nil end
    if shop.status ~= "ok" or not shop.open or not shop.window or not live.window_ref
        or live.npc_id ~= self.job.npc or (live.buy_tab_index ~= 0 and live.buy_tab_index ~= 1)
        or shop.window.instance_ref ~= live.window_ref or shop.npc_id ~= self.job.npc
        or shop.buy_tab_index ~= live.buy_tab_index or not shop.unavailable or #shop.unavailable > 0
        or shop.quantity_dialog or not shop.buy_items or shop.busy == nil then return nil, "shop_window_changed" end
    return {open = true, npc_id = shop.npc_id, busy = shop.busy, buy_items = shop.buy_items,
        recharges = live.recharges, groups = live.groups}
end

-- 同号多行不能任选其一。保留原行供调用方核对单件价和部位。
function M.listing(live)
    local rows = {}
    for _, row in ipairs(live.buy_items or {}) do
        local id = row.item_id
        if id then rows[id] = rows[id] == nil and row or false end
    end
    return rows
end

local function positive_price(price)
    if type(price) ~= "number" or not math.tointeger(price) or price <= 0 then return nil, "price_unavailable" end
    return math.tointeger(price)
end

function M.unit_price(row)
    if row == false then return nil, "ambiguous_quote" end
    if not row then return nil, "unavailable" end
    if row.bundle_quantity ~= 1 then return nil, "unsupported_bundle" end
    return positive_price(row.unit_price)
end

function M.quote(live, order, listing)
    if order.kind == "buy" then return M.unit_price(listing[order.item_id]) end
    local rows = live.groups
    if order.kind == "recharge" then rows = live.recharges end
    local match
    for _, row in ipairs(rows or {}) do
        if row.item_id == order.item_id and (not order.slot or row.slot == order.slot) then
            if match then return nil, "ambiguous_quote" end
            match = row
        end
    end
    if not match then return nil, order.kind == "recharge" and "recharge_unavailable" or "unavailable" end
    if match.capacity ~= order.target or (order.slot and match.quantity ~= order.have) then
        return nil, "group_changed"
    end
    return positive_price(match.cost)
end

-- 北斗按剩余枚数计算整组附加价，先将每枚价格折成 1/32，再对整组向上取整。
function M.ammo_proceeds(info, count)
    return info.base_price + (count * info.unit_ticks + 31) // 32
end

local function group_changed(tx, p)
    -- 充值只能改变原槽；买组必须多出一个原先空闲的满槽，旧组不能变。
    local added = 0
    for slot, old in pairs(tx.slots_before) do
        if old.item_id // 10000 == tx.item_id // 10000 then
            local now = p.slots[slot]
            local expected = slot == tx.slot and tx.target or old.quantity
            if not now or now.item_id ~= old.item_id or now.quantity ~= expected then return false end
        end
    end
    for slot, now in pairs(p.slots) do
        if now.item_id // 10000 == tx.item_id // 10000 then
            local old = tx.slots_before[slot]
            if not old then
                if now.item_id ~= tx.item_id or now.quantity ~= tx.target then return false end
                added = added + 1
            elseif old.item_id ~= now.item_id then
                return false
            end
        end
    end
    return added == (tx.kind == "buy_group" and 1 or 0)
end

function M.confirm(tx, p)
    if p.error or p.character_id ~= tx.character_id or p.mesos ~= tx.mesos_before - tx.cost then
        return false, "wallet_unconfirmed"
    end
    if tx.kind == "buy" then
        if p.counts[tx.item_id] ~= tx.quantity_before + tx.count then return false, "quantity_unconfirmed" end
    elseif not group_changed(tx, p) then
        return false, "group_unconfirmed"
    end
    return true
end

-- 定向购装跨会话，须把宿主回执与交接前的原单匹配。
function M.confirm_purchase(fence, response, mesos, inventory)
    local op, result = response.operation, response.result
    if not fence or fence.session ~= response.previous_session or fence.character ~= response.character_id then
        return "trade_receipt_mismatch"
    end
    for key, value in pairs(fence.operation) do
        if op[key] ~= value then return "trade_receipt_mismatch" end
    end
    if not result.ok then
        if result.status ~= "rejected" then return "trade_unconfirmed" end
        return
    end
    if mesos ~= fence.mesos - op.unit_price then return "wallet_unconfirmed" end
    for _, row in ipairs(inventory.items) do
        if row.slot == result.slot and row.item_id == op.item_id and row.equipment
            and row.equipment.instance_fingerprint == result.fingerprint and row.equipment.object_ref == result.object_ref then
            return
        end
    end
    return "purchase_unconfirmed"
end

-- 卖出还需核对原槽及同号总量；原槽清空但物品只是挪到别处不能算成交。
local function stock(inv, op)
    local total, occupied = 0, false
    for _, row in ipairs(inv.items) do
        if row.inventory_type == op.item_id // 1000000 then
            if row.slot == op.slot then occupied = true end
            if row.item_id == op.item_id then
                if not row.quantity then return end
                total = total + row.quantity
            end
        end
    end
    return total, occupied
end

local function settle(self, ctx, result)
    local fence = self.trade_fence
    -- 超时跳帧可能发生在记账、收据清理或写事件之间。先撤销意图，不能重复累计同一笔。
    fence.settling = true
    ctx.game.player.stop("owned")
    local op, reason = fence.operation
    if result.ok and result.proceeds and (result.proceeds < 0 or result.proceeds > op.max_proceeds) then
        reason = "wallet_unconfirmed"
    elseif self.on_trade then
        reason = self.on_trade(self, result)
    end
    if not reason then reason = M.clear(self) end
    if not self.trade_event then return reason end
    local start = fence.started
    self.trade_event(ctx, "agent/trade", {kind = op.kind, item_id = op.item_id, slot = op.slot, count = op.count,
        status = reason or result.status, reason = result.reason, proceeds = result.proceeds, cost = result.cost,
        ammo_quote = result.ammo_quote,
        started_ms = math.floor(start * 1000), elapsed_ms = math.floor((ctx.tick.time - start) * 1000)})
    return reason
end

function M.submit(self, ctx, op, view, sale)
    if self.trade_error or self.trade_fence then return "trade_unconfirmed" end
    local total = stock(ctx.game.inventory, op)
    if not total then return "quantity_unavailable" end
    if op.kind == "shop_buy" then
        -- 选货时已确认唯一单件正价；提交前还要绑定实际页签、行号和原价。
        for _, row in ipairs(view.buy_items) do
            if row.item_id == op.item_id and row.raw_price == op.unit_price then
                op.index = math.tointeger(row.index)
            end
        end
        op.buy_tab_index = math.tointeger(self.live.buy_tab_index)
        if not op.index or not op.buy_tab_index then return "shop_quote_changed" end
    end
    op.window_ref = self.live.window_ref
    for key, value in pairs(op) do
        if type(value) == "number" then
            if not math.tointeger(value) then return "shop_operation_invalid" end
            op[key] = math.tointeger(value)
        end
    end
    local reason = M.stage(self, ctx, op, total, sale)
    if reason then return reason end
    local ok, why = ctx.game.player.shop_trade(op)
    if not ok then
        reason = settle(self, ctx, {ok = false, status = "rejected", reason = why})
        return reason or why or "shop_trade_rejected"
    end
end

-- 已经派发时只观察。商店解忙、总量和钱包可能在不同拍生效，不能因其中一项先变就继续。
function M.poll(self, ctx)
    local game, fence = ctx.game, self.trade_fence
    local op, p = fence.operation, self.stock
    if fence.settling then return true, "trade_unconfirmed" end
    if not game.world.ready or game.world.map_id ~= fence.map_id or game.world.scene_generation ~= fence.scene_generation
        or game.character.id ~= fence.character or ctx.tick.script_id ~= fence.session then
        return true, "trade_identity_changed"
    end
    local slot = game.player.status().slots.transaction
    local ours = slot.feedback_session_id == ctx.tick.script_id
    if ours and slot.effect == "rejected" and slot.dispatched == false then
        return true, settle(self, ctx, {ok = false, status = "rejected", reason = slot.reason})
    end
    local window, reason = M.window(self, ctx)
    if reason then return true, reason end
    if window and ours and slot.dispatched and slot.input_action == "shop_trade" and slot.input_item_id == op.item_id
        and not window.busy and not p.error and p.mesos and slot.shop_quote then
        local total, occupied = stock(game.inventory, op)
        -- 飞镖和子弹的原版整组报价仍要过原生限额，但不能用它代替北斗实际结算额。
        local amount = fence.ammo_proceeds or slot.shop_quote * op.count
        if fence.ammo_proceeds and (slot.shop_quote < 0 or slot.shop_quote > op.max_proceeds) then
            return true, "shop_quote_changed"
        end
        if op.kind == "shop_buy" then
            if op.unit_price ~= slot.shop_quote then return true, "shop_quote_changed" end
            if total == fence.quantity + op.count and p.mesos == fence.mesos - amount then
                return true, settle(self, ctx, {ok = true, status = "bought", cost = amount})
            end
        elseif not occupied and total == fence.quantity - op.count and p.mesos == fence.mesos + amount then
            -- 零价也清包：原格腾空、总量准确减少、钱包不变。
            return true, settle(self, ctx, {ok = true, status = "sold", proceeds = amount,
                ammo_quote = fence.ammo_proceeds and slot.shop_quote})
        end
    end
    -- 长帧之后先核对当前原单。只有仍然没有充分证据才结束本轮并保留收据。
    if ctx.tick.time - fence.started >= 2 then return true, "trade_unconfirmed" end
    return false
end

return M
