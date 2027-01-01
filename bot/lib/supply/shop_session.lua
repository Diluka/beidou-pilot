-- 同一家普通商店内只允许一笔未确认事务。选货和额度仍由 trade / commerce 决定。
local commerce = require("lib.supply.commerce")
local trade = require("lib.supply.trade")
local log = require("lib.io")
local M = {}

-- 不把上一拍的 game 代理带到下一拍。充值报价由宿主按原槽核验，普通货单看本拍。
function M.window(self, ctx)
    local shop, live = ctx.game.shop, self.live
    if not shop or shop.status ~= "ok" or not shop.open or not shop.window or not live.window_ref
        or (live.buy_tab_index ~= 0 and live.buy_tab_index ~= 1)
        or shop.window.instance_ref ~= live.window_ref or shop.npc_id ~= self.job.npc
        or shop.buy_tab_index ~= live.buy_tab_index or not shop.unavailable or #shop.unavailable > 0
        or shop.quantity_dialog or not shop.buy_items or shop.busy == nil then return nil end
    return {open = true, npc_id = shop.npc_id, busy = shop.busy, buy_items = shop.buy_items,
        recharges = live.recharges, groups = live.groups}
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
    local fence, job = self.trade_fence, self.job
    -- 超时跳帧可能发生在记账、收据清理或写事件之间。先撤销意图，不能重复累计同一笔。
    fence.settling = true
    ctx.game.player.stop("owned")
    local op, reason = fence.operation
    if op.kind == "shop_buy" then
        if result.ok then
            local ok, why = trade.confirm(self.cycle, self.stock)
            if not ok then return why end
            -- 关店后会改用全图货单重新选药。本轮已买到的替代品不能又变成待售杂物。
            job.restocked_ids = job.restocked_ids or {}
            job.restocked_ids[tostring(op.item_id)] = true
        else
            trade.reject(self.cycle, result.reason)
            job.close = true
        end
        reason = commerce.clear(self)
    else
        reason = commerce.settle_sale(self, result)
    end
    local start = fence.started
    log.event(ctx, "agent/trade", {kind = op.kind, item_id = op.item_id, slot = op.slot, count = op.count,
        status = reason or result.status, reason = result.reason, proceeds = result.proceeds, cost = result.cost,
        ammo_quote = result.ammo_quote,
        started_ms = math.floor(start * 1000), elapsed_ms = math.floor((ctx.tick.time - start) * 1000)})
    return reason
end

function M.submit(self, ctx, op, view)
    if self.trade_error or self.trade_fence then return "trade_unconfirmed" end
    local total = stock(ctx.game.inventory, op)
    if not total then return "quantity_unavailable" end
    if op.kind == "shop_buy" then
        -- trade.step 已确认唯一单件正价；提交前还要绑定实际页签、行号和原价。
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
    local reason = commerce.stage(self, ctx, op, total)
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
    local window = M.window(self, ctx)
    if not window then return true, "shop_window_changed" end
    if ours and slot.dispatched and slot.input_action == "shop_trade" and slot.input_item_id == op.item_id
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
    if ctx.tick.time - fence.started >= 2 then return true, "trade_unconfirmed" end
    return false
end

return M
