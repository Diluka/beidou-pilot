-- 只交付下一笔意图。主控负责导航、开关店和派发；未知结果保留 pending，不能重放。
local supplies = require("lib.supply.plan")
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
        -- 同等覆盖选同图，其次按导航代价。两瓶兼用药仍只覆盖 HP、MP 两类。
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

local function room(p, order)
    local remaining = 0
    for _, row in pairs(p.slots) do
        if row.item_id == order.item_id then remaining = remaining + math.max(0, order.stack_max - row.quantity) end
    end
    return remaining
end

local function goal(role, tier)
    if tier == "hour" then return (role.target + 1) // 2 end
    return tier == "low" and role.low or role.target
end

-- 同号药可以接着堆，原槽充值不占新格；新镖和枪弹每组各占一格。
function M.slots_needed(p, tier, books)
    local slots = p.other_slots or 0
    local shared = books and books > 0 and p.shared_medicine and supplies.shared_stock(p, p.roles, books)
    for _, order in ipairs(p.orders) do
        if order.kind == "buy_group" then
            local ammo = p.roles.ammo
            local short = tier and math.max(0, goal(ammo, tier) - ammo.capacity)
            slots = slots + (short and (short + order.target - 1) // order.target or order.count)
        elseif order.kind == "buy" and order.role ~= "food" then
            local count = order.count
            if order.role == "ammo" then
                if tier == "hour" then count = order.hour or count end
                if tier == "low" then count = order.needed end
            elseif books then
                -- 比较开书前后仍需留给商店的格数，两栏可能共买同号药。
                count = 0
                for _, name in ipairs({"hp", "mp"}) do
                    local role = p.roles[name]
                    if role and role.item_id == order.item_id then
                        local have = shared and shared[name] or role.have + (p.manual_roles[name] and books * 10 or 0)
                        count = count + math.max(0, goal(role, tier) - have)
                    end
                end
            elseif tier == "hour" then count = order.hour or count
            elseif tier == "low" then count = order.needed
            end
            local missing = math.max(0, count - room(p, order))
            slots = slots + (missing + order.stack_max - 1) // order.stack_max
        end
    end
    return slots
end

local function batch(p, order, price, wanted, free)
    local budget = p.mesos - (p.return_fare or 0)
    if price > budget then return nil, "insufficient_mesos" end
    if order.kind == "recharge" then return order.count, price end
    if order.kind == "buy_group" then
        if free < 1 then return nil, "inventory_full" end
        return 1, price
    end
    local stack = order.stack_max
    if not stack or stack < 1 then return nil, "capacity_unavailable" end
    -- 旧堆可能带有不同署名。一次报价不能同时依赖余堆和新格，成交后再看实际占格。
    local space = free > 0 and free * stack or room(p, order)
    if space == 0 then return nil, "inventory_full" end
    local count = math.min(wanted, space, budget // price, 1000)
    return count, count * price
end

function M.step(cycle, p, shop, live, expand)
    local reason = bind(cycle, p)
    if reason then return { kind = "hold", reason = reason } end
    if not p.map_id or p.map_id ~= shop.map_id or not live or live.npc_id ~= shop.npc_id or live.open == false
        or live.busy ~= false or live.quantity_dialog or (live.unavailable and #live.unavailable > 0) then
        return { kind = "wait", reason = "shop_unconfirmed" }
    end
    if not p.mesos then return { kind = "wait", reason = "mesos_unavailable" } end
    -- 先保安全量。空间紧张时先分给各项一小时用量，避免一项买满两小时挤掉其他物资。
    local tight = p.demand and M.slots_needed(p) > p.free_slots
    if p.demand and not tight then
        local budget = p.mesos - (p.return_fare or 0)
        for _, order in ipairs(p.orders) do
            local price = quote(live, order)
            if price then budget = budget - price * (order.kind == "recharge" and 1 or order.count) end
        end
        tight = budget < 0
    end
    for pass = 1, 3 do
        -- 本店买不到的物资仍需保留一小时空间。剩余原堆始终可补。
        local free = p.free_slots
        if tight and pass == 3 then free = math.max(0, free - M.slots_needed(p, "hour")) end
        for _, order in ipairs(p.orders) do
            local wanted
            if pass == 1 and not (tight and order.role == "food") then
                if order.kind == "buy" then wanted = order.needed
                elseif p.roles.ammo.safe == false then wanted = order.count end
            elseif pass == 2 and tight then
                local ammo = p.roles.ammo
                if order.kind == "buy" then wanted = order.hour
                elseif ammo.have * 2 < ammo.target then wanted = order.count end
            elseif pass == 3 then
                wanted = order.count
            end
            if wanted and wanted > 0 and supports(cycle, p, shop, order) then
                local price, why = quote(live, order)
                local count, cost
                if price then
                    count, cost = batch(p, order, price, wanted, free)
                    if not count then why = cost end
                    -- 先确认本店能买且确有容量缺口，再交还主控关店扩格。未产生待核订单。
                    if expand and order.role ~= "food" and order.kind ~= "recharge" and (count or why == "inventory_full") then
                        return {kind = "expand"}
                    end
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
