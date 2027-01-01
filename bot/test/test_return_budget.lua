-- 回程费限制每笔可花的金币，不改变交易回读时使用的钱包余额。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local restock = require("lib.supply.restock")
local commerce = require("lib.supply.commerce")

local shop = { map_id = 100, npc_id = 11, items = { 2060000, 2070000 }, recharge = true }
local live = {
    npc_id = 11, open = true, busy = false,
    buy_items = { { item_id = 2060000, unit_price = 2, bundle_quantity = 1 } },
    recharges = { { item_id = 2070000, slot = 1, quantity = 400, capacity = 500, cost = 100 } },
    groups = { { item_id = 2070000, capacity = 500, cost = 500 } },
}
local p = {
    character_id = 42, map_id = 100, free_slots = 2, slots = {}, counts = {},
    roles = { ammo = { family = 206, safe = false } },
    orders = { { kind = "buy", role = "ammo", item_id = 2060000, stack_max = 1000, needed = 30, count = 500 } },
}

-- 先补安全量，下一批只花剩下的 40；回读失败时即使票价变化也不能再发一笔。
local cycle = restock.new()
p.mesos, p.return_fare = 900, 800
local tx = restock.step(cycle, p, shop, live)
assert(tx.count == 30 and tx.cost == 60 and tx.mesos_before == 900)
p.mesos, p.counts[2060000] = 840, 30
assert(restock.confirm(cycle, p))
p.roles.ammo.safe, p.orders[1].needed, p.orders[1].count = true, 0, 470
tx = restock.step(cycle, p, shop, live)
assert(tx.count == 20 and tx.cost == 40 and tx.mesos_before == 840)
p.mesos, p.counts[2060000], p.return_fare = 0, 50, 0
local ok, reason = restock.confirm(cycle, p)
assert(not ok and reason == "wallet_unconfirmed" and cycle.pending == tx)
p.mesos = 800
assert(restock.step(cycle, p, shop, live).kind == "hold")
assert(restock.confirm(cycle, p) and #cycle.confirmed == 2)
assert(restock.step(restock.new(), p, shop, live).count == 400)
p.return_fare = nil
assert(restock.step(restock.new(), p, shop, live).count == 400)

p.return_fare = 800
for _, wallet in ipairs({ 799, 800, 801 }) do
    p.mesos = wallet
    cycle = restock.new()
    assert(restock.step(cycle, p, shop, live).kind == "next_shop")
    assert(not cycle.pending and cycle.reasons["buy:2060000:0"] == "insufficient_mesos")
end

-- 充值与整组购买必须付全价，差一金币也不能动用车费。
p.roles.ammo = { family = 207, safe = false, missing_groups = 1 }
p.slots = { { item_id = 2070000, quantity = 400 } }
for _, order in ipairs({
    { kind = "recharge", role = "ammo", item_id = 2070000, slot = 1, have = 400, target = 500, count = 100 },
    { kind = "buy_group", role = "ammo", item_id = 2070000, target = 500, count = 1 },
}) do
    local price = order.slot and 100 or 500
    p.orders, p.mesos = { order }, 800 + price - 1
    assert(restock.step(restock.new(), p, shop, live).kind == "next_shop")
    cycle, p.mesos = restock.new(), 800 + price
    tx = restock.step(cycle, p, shop, live)
    assert(tx.kind == order.kind and tx.cost == price and tx.mesos_before == 800 + price)
    p.mesos = 800
    if order.slot then
        p.slots = { { item_id = 2070000, quantity = 500 } }
    else
        p.slots = { p.slots[1], { item_id = 2070000, quantity = 500 } }
    end
    assert(restock.confirm(cycle, p))
end

-- 用可实际穿戴的升级品核对购装计划、现场筛价和交给执行器的保留额。
local function hat(id, defense)
    return { item_id = id, inventory_type = 1, slot = -1, quantity = 1, info = { known = true }, equipment = {
        facts_complete = true, ordinary = true, body_slots = { -1 }, destination_slot = -1,
        instance_fingerprint = ("a"):rep(32), object_ref = "eq1|client|run|42|7|1|-1|" .. ("a"):rep(32) .. "|aa",
        requirements_known = true, requirements = { job = 0, level = 5, strength = 0, dexterity = 0,
            intelligence = 0, luck = 0, pop = 0 },
        expiration = "150842304000000000", remaining_upgrade_slots = 7, upgrade_count = 0,
        strength = 0, dexterity = 0, intelligence = 0, luck = 0, max_hp = 0, max_mp = 0,
        weapon_attack = 0, magic_attack = 0, weapon_defense = defense, magic_defense = 0,
        accuracy = 0, avoidability = 0, hands = 0, speed = 0, jump = 0,
    } }
end
local game = {
    world = { ready = true, scene_generation = 7 },
    character = { status = "ok", id = 42, job = 300, level = 15, str = 5, dex = 50, int = 4, luk = 4 },
    inventory = { status = "ok", checksums_valid = true, unavailable = {}, capacities = { ["1"] = 2, ["4"] = 2 },
        equipped = { hat(1002008, 5) }, items = { { inventory_type = 4, slot = 1, item_id = 4000000, quantity = 1 } } },
}
local policy = {
    equipment_max_cost = 500, equipment_mesos_reserve = 500, max_count = 3, max_proceeds = 10, item_ids = {},
    items = { [1002033] = hat(1002033, 8), [4000000] = { info = { known = true } } },
}
shop.equipment, shop.accepts = { 1002033 }, { [4] = true }
live.buy_items = { { item_id = 1002033, unit_price = 500, bundle_quantity = 1, body_slots = { -1 } } }
local worker = {
    root = "tmp/bot-test-build/return-budget", stock = p, live = live, job = {}, report = {}, gear = { state = {} },
    catalog = { commerce = policy, accepts = shop.accepts },
}
assert(os.execute("mkdir -p tmp/bot-test-build/return-budget"))
local projection = assert(io.open(worker.root .. "/management.state", "w"))
assert(projection:write("manage_sell_items=1\nmanage_buy_equipment=1\n"))
assert(projection:close())
p.safe_to_resume = true
for _, case in ipairs({ { 800, 800 }, { 300, 500 }, { 0, 500 }, { nil, 500 } }) do
    local fare, reserve = case[1], case[2]
    p.return_fare, p.mesos = fare, reserve
    commerce.plan(worker, game, p, worker.job)
    assert(not p.can_buy_equipment and commerce.order(worker, shop, false).kind == "shop_sell")
    p.mesos = reserve + 499
    commerce.plan(worker, game, p, worker.job)
    assert(p.can_buy_equipment and not commerce.order(worker, shop, true))
    p.mesos = reserve + 500
    commerce.plan(worker, game, p, worker.job)
    local op = assert(commerce.order(worker, shop, true))
    assert(op.mesos_reserve == reserve and op.unit_price == 500 and p.mesos == reserve + 500)
end
assert(os.remove(worker.root .. "/management.state"))
print("return budget ok")
