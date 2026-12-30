-- 只交付下一笔意图。主控负责导航、开关店和派发；未知结果保留 pending，不能重放。
local M = {}

function M.new()
    return { skipped = {}, rejected = {}, confirmed = {}, reasons = {} }
end

local function store(shop)
    return string.format("%d:%d", shop.map_id, shop.npc_id)
end

local function key(order)
    return order.kind .. ":" .. order.item_id .. ":" .. (order.slot or 0)
end

function M.skip(cycle, shop, reason)
    cycle.skipped[store(shop)] = reason or "unreachable"
end

-- 首次盘点限定可新增组数；途中丢失旧组也不追加新购。
local function bind(cycle, p)
    if cycle.pending then return "transaction_unconfirmed" end
    if p.error then return p.error end
    if not cycle.character_id then
        cycle.character_id = p.character_id
        local ammo = p.roles.ammo
        cycle.family = ammo and ammo.family
        cycle.new_groups = ammo and ammo.missing_groups or 0
    end
    if cycle.character_id ~= p.character_id then return "character_changed" end
end

local function supports(cycle, p, shop, order)
    local id = store(shop)
    if cycle.skipped[id] or (cycle.rejected[id] and cycle.rejected[id][key(order)]) then return false end
    if order.kind == "recharge" then return not cycle.recharge_blocked and shop.recharge == true end
    if order.kind == "buy_group" and (cycle.new_groups <= 0 or cycle.family ~= p.roles.ammo.family) then
        return false
    end
    for _, item in ipairs(shop.items or {}) do
        if item == order.item_id then return true end
    end
    return false
end

function M.choose(cycle, p, shops)
    local reason = bind(cycle, p)
    if reason then return nil, reason end
    local best, coverage = nil, 0
    -- 盘点只读一次背包。按仍缺的用途算覆盖，不让全局预选药号或同药合单遮蔽其他店。
    local medicines = {}
    for role, options in pairs(p.medicines) do
        local entry = p.roles[role]
        if not entry or entry.missing > 0 then medicines[role] = options end
    end
    for _, order in ipairs(p.orders) do
        local k = key(order)
        if not cycle.reasons[k] then
            cycle.reasons[k] = order.kind == "recharge" and "recharge_unavailable" or "unavailable"
        end
    end
    for _, shop in ipairs(shops) do
        local id = store(shop)
        if cycle.skipped[id] then goto continue end
        local reachable = shop.reachable == true and type(shop.cost) == "number" and shop.cost >= 0
        local covered, count = {}, 0
        local rejected = cycle.rejected[id]
        for role, options in pairs(medicines) do
            for _, item in ipairs(shop.items) do
                if options[item] and not (rejected and rejected["buy:" .. item .. ":0"]) then
                    covered[role], count = true, count + 1
                    break
                end
            end
        end
        for _, order in ipairs(p.orders) do
            local role = order.role
            local medicine = p.medicines[role] ~= nil
            if (medicine and covered[role]) or (not medicine and supports(cycle, p, shop, order)) then
                if reachable then
                    if not covered[role] then count = count + 1 end
                    covered[role] = true
                    cycle.reasons[key(order)] = nil
                elseif cycle.reasons[key(order)] then
                    cycle.reasons[key(order)] = "unreachable"
                end
            end
        end
        -- 同等覆盖选同图，其次按导航代价。两瓶兼用药仍只覆盖 HP、MP 两类，不抵额外缺卷。
        local nearby = shop.map_id == p.map_id
        local best_nearby = best and best.map_id == p.map_id
        local cheaper = reachable and best and (shop.cost < best.cost
            or (shop.cost == best.cost and (shop.fare or 0) < (best.fare or 0)))
        if reachable and count > 0 and (count > coverage or (count == coverage
            and ((nearby and not best_nearby) or (nearby == best_nearby and cheaper)))) then
            best, coverage = shop, count
        end
        ::continue::
    end
    if best then return best end
    return nil, p.complete and "complete" or "partial"
end

local function reject(cycle, shop, order, reason)
    local id, k = store(shop), key(order)
    cycle.rejected[id] = cycle.rejected[id] or {}
    cycle.rejected[id][k] = reason
    cycle.reasons[k] = reason
end

-- 只用于有明确未派发或明确未成交证据的情况。超时、回读不符不能走此分支。
function M.reject(cycle, reason)
    local tx = assert(cycle.pending)
    reject(cycle, tx, tx, reason or "rejected")
    cycle.pending = nil
end

local function quote(live, order)
    local rows = live.buy_items
    if order.kind == "recharge" then rows = live.recharges end
    if order.kind == "buy_group" then rows = live.groups end
    local match
    for _, row in ipairs(rows or {}) do
        if row.item_id == order.item_id and (not order.slot or row.slot == order.slot) then
            if match then return nil, "ambiguous_quote" end
            match = row
        end
    end
    if not match then return nil, order.kind == "recharge" and "recharge_unavailable" or "unavailable" end
    local price = match.cost
    if order.kind == "buy" then
        if match.bundle_quantity ~= 1 then return nil, "unsupported_bundle" end
        price = match.unit_price
    elseif match.capacity ~= order.target or (order.slot and match.quantity ~= order.have) then
        return nil, "group_changed"
    end
    if type(price) ~= "number" or not math.tointeger(price) or price <= 0 then return nil, "price_unavailable" end
    return math.tointeger(price)
end

local function batch(p, order, price, safety)
    local budget = p.mesos - (p.return_fare or 0)
    if price > budget then return nil, "insufficient_mesos" end
    if order.kind == "recharge" then return order.count, price end
    if order.kind == "buy_group" then
        if p.free_slots < 1 then return nil, "inventory_full" end
        return 1, price
    end
    local stack = order.stack_max
    if not stack or stack < 1 then return nil, "capacity_unavailable" end
    local space = p.free_slots * stack
    for _, row in pairs(p.slots) do
        if row.item_id == order.item_id then space = space + math.max(0, stack - row.quantity) end
    end
    if space == 0 then return nil, "inventory_full" end
    local count = math.min(safety and order.needed or order.count, space, budget // price, 1000)
    return count, count * price
end

function M.step(cycle, p, shop, live)
    local reason = bind(cycle, p)
    if reason then return { kind = "hold", reason = reason } end
    if not p.map_id or p.map_id ~= shop.map_id or not live or live.npc_id ~= shop.npc_id or live.open == false
        or live.busy ~= false or live.quantity_dialog or (live.unavailable and #live.unavailable > 0) then
        return { kind = "wait", reason = "shop_unconfirmed" }
    end
    if not p.mesos then return { kind = "wait", reason = "mesos_unavailable" } end
    -- 先按清单顺序保卷、红蓝药、适用弹药和食品的安全量，再补余量。
    for _, safety in ipairs({ true, false }) do
        for _, order in ipairs(p.orders) do
            local urgent = order.kind == "buy" and order.needed > 0
                or (order.role == "ammo" and p.roles.ammo.safe == false)
            if (not safety or urgent) and supports(cycle, p, shop, order) then
                local price, why = quote(live, order)
                local count, cost
                if price then
                    count, cost = batch(p, order, price, safety)
                    if not count then why = cost end
                end
                if count then
                    local tx = {
                        kind = order.kind, item_id = order.item_id, slot = order.slot, count = count, cost = cost,
                        character_id = p.character_id, map_id = p.map_id, npc_id = shop.npc_id, mesos_before = p.mesos,
                        quantity_before = order.slot and order.have or (p.counts[order.item_id] or 0),
                        target = order.target,
                    }
                    if order.kind ~= "buy" then tx.slots_before = p.slots end
                    cycle.pending = tx
                    return tx
                end
                reject(cycle, shop, order, why)
            end
        end
    end
    return { kind = "next_shop", reason = p.complete and "complete" or "no_more_orders" }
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

function M.confirm(cycle, p)
    local tx = cycle.pending
    if not tx then return false, "no_pending_transaction" end
    if p.error or p.character_id ~= tx.character_id or p.mesos ~= tx.mesos_before - tx.cost then
        return false, "wallet_unconfirmed"
    end
    if tx.kind == "buy" then
        if p.counts[tx.item_id] ~= tx.quantity_before + tx.count then return false, "quantity_unconfirmed" end
    elseif not group_changed(tx, p) then
        return false, "group_unconfirmed"
    end
    if tx.kind == "buy_group" then cycle.new_groups = cycle.new_groups - 1 end
    cycle.reasons[key(tx)] = nil
    tx.slots_before = nil
    cycle.confirmed[#cycle.confirmed + 1] = tx
    cycle.pending = nil
    return true
end

return M
