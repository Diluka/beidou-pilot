-- 补给到店时，原生可穿部位不代表出售资格；开窗前的换装决定本轮能卖哪些旧件。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local function gear(slot, id, tag, defense, job)
    local fp = tag:rep(32)
    local e = {
        ordinary = true,
        instance_fingerprint = fp,
        object_ref = ("eq1|mock-client|run|42|1|1|%d|%s|%s"):format(slot, fp, tag),
        body_slots = job and {} or { -7 },
        requirements_known = true,
        requirements = { job = job or 0, level = 0, strength = 0, dexterity = 0, intelligence = 0, luck = 0, pop = 0 },
        expiration = "150842304000000000",
        remaining_upgrade_slots = job and 7 or 5,
        upgrade_count = 0,
        strength = 0,
        dexterity = 0,
        intelligence = 0,
        luck = 0,
        max_hp = 0,
        max_mp = 0,
        weapon_attack = 0,
        magic_attack = 0,
        weapon_defense = defense,
        magic_defense = 0,
        accuracy = 0,
        avoidability = 0,
        hands = 0,
        speed = 0,
        jump = 0,
    }
    return { inventory_type = 1, slot = slot, quantity = 1, item_id = id, equipment = e }
end

local function fixture(mode)
    local c = Client.new()
    if mode == "disabled" then
        c:manage("restock", "sell_equipment")
    else
        c:manage("restock", "sell_equipment", "equip")
    end
    c:allow("equip", "shop_trade")
    c.world.map_id = 100
    local ch = c.character
    ch.job, ch.str, ch.dex, ch.int, ch.luk = 400, 4, 56, 4, 96
    ch.mesos, ch.mesos_checksum_valid = 9000, true
    c.scene.npcs = { { template_id = 11, object_id = 55, x = 10, y = 100 } }
    c.inventory.capacities = { ["1"] = 24, ["2"] = 24 }
    c.inventory.equipped = { gear(-7, 1072001, "a", 2) }
    c.inventory.items = {
        gear(1, 1072085, "b", 13),
        gear(2, 1072005, "c", 2),
        gear(3, 1041013, "d", 18, 4),
        gear(4, 1041006, "e", 4, 0),
        { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 399 },
        { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 400 },
    }
    local lines = {
        "3\t2120000\t2\t1",
        "2000002\t100\t0\t300\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "100\t11\t1\t2\t2000002\t2000003\t3",
        "ok\t10000\t1000000\t0\t0\t0\t4",
    }
    for _, spec in ipairs({
        "1072001\t0\t-7\t5\t0\t0\t0",
        "1072005\t0\t-7\t5\t0\t0\t0",
        "1041013\t0\t-5\t7\t0\t0\t4",
        "1041006\t0\t-5\t7\t0\t0\t0",
    }) do
        lines[#lines + 1] = spec .. ("\t0"):rep(20) .. "\t150842304000000000"
    end
    c:write("agent-supply.tsv", table.concat(lines, "\n") .. "\n")
    return c
end

local function arrive(mode)
    local c = fixture(mode)
    if mode == "unsafe" then c.terrain.monster_spawns = { { x = 20, y = 100 } } end
    if mode == "landing" then
        c.character.on_ground, c.character.action_idle = false, false
    end
    c:start({
        agent_maintenance = true,
        agent_resume = {
            character_id = 42,
            previous_session = ("f"):rep(32),
            operation = { kind = "teleport", destination = 100 },
            resume = { kind = "supply", auto = true, target = 100, npc = 11 },
            result = { ok = true, scene_generation = 1, map_id = 100 },
        },
    })
    return c
end

local function operation(c, kind)
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local session = c:session(c.id)
    assert(session.control_released and session.return_value.operation.kind == kind)
    return session.return_value
end

local c = arrive("landing")
c:advance(200)
assert(not c:read("agent-operation.request") and c:count("equip") == 0, "传送落地前不能抢先开店或穿戴")
c.character.on_ground, c.character.action_idle, c.character.drop_gate_open = true, true, false
c:advance(200)
assert(not c:read("agent-operation.request") and c:count("equip") == 0, "落地时背包仍忙，先等换装机会")
c.character.drop_gate_open = true
local equip = c:expect("equip")
assert(equip.destination == -7 and equip.ref == c.inventory.items[1].equipment.object_ref)
c:dispatch(equip)
c:advance(200)
assert(not c:read("agent-operation.request") and c:read("equipment.receipt.lua"))
c.inventory.equipped[1], c.inventory.items[1] = gear(-7, 1072085, "b", 13), gear(1, 1072001, "a", 2)
local open = operation(c, "shop_open")
assert(not c:read("equipment.receipt.lua") and c:read("equipment-proofs.log"):find(("a"):rep(32)))
local ref = "0x500:0xaa:0x0"
local rows = { { index = 0, item_id = 2000002, unit_price = 10, raw_price = 10, bundle_quantity = 1 } }
c.shop = {
    status = "ok",
    open = true,
    npc_id = 11,
    busy = false,
    buy_tab_index = 0,
    window = { instance_ref = ref },
    unavailable = {},
    buy_items = rows,
}
open.previous_session = c.id
open.result = {
    ok = true,
    scene_generation = 1,
    map_id = 100,
    shop = { npc_id = 11, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = rows },
}
c:write("agent-operation.request", "")
c:start({ agent_maintenance = true, agent_resume = open, handoff_from = c.id })
local expected = { 1072001, 1072005, 1041013 }
for index = 1, 3 do
    local sale = c:expect("shop_trade", index)
    assert(sale.selling and sale.item_id == expected[sale.target] and sale.count == 1)
    expected[sale.target] = nil
    c:feedback(sale, { dispatched = true, shop_quote = 1, session_id = c.id })
    for i, row in ipairs(c.inventory.items) do
        if row.item_id == sale.item_id then
            table.remove(c.inventory.items, i)
            break
        end
    end
    c.character.mesos = c.character.mesos + 1
end
local buy = c:expect("shop_trade", 4)
assert(not buy.selling and buy.item_id == 2000002 and buy.count == 1)
assert(c:read("equipment-proofs.log"):find("sold 1-" .. ("a"):rep(32), 1, true))
assert(c.inventory.items[1].item_id == 1041006, "仅性别不合必须保留")
c:feedback(buy, { dispatched = true, shop_quote = 10, session_id = c.id })
c.inventory.items[2].quantity, c.character.mesos = 400, c.character.mesos - 10
local close = operation(c, "shop_close")
assert(close.resume.sold_slots == 3 and close.resume.proofs == 1 and close.resume.sold == 2)
assert(not c:read("agent-trade.receipt.lua") and c:count("shop_trade") == 4)

for _, mode in ipairs({ "disabled", "unsafe", "rejected", "busy" }) do
    c = arrive(mode)
    if mode == "busy" then
        c.character.drop_gate_open = false
        c:advance(2200)
    end
    if mode == "rejected" then c:reject(c:expect("equip"), "input_busy") end
    operation(c, "shop_open")
    assert(c:count("equip") == (mode == "rejected" and 1 or 0) and not c:read("equipment-proofs.log"))
end

-- 唯一的出售机会来自换装。刚巡检过就捡到新鞋，手动补给也要先换，不能因药满直接结束。
c = fixture()
local shoes = c.inventory.items[1]
c.inventory.items = { c.inventory.items[5], c.inventory.items[6] }
c.inventory.items[1].quantity = 400
c:start(true)
c:advance(300)
c.inventory.items[3] = shoes
local id = c:command("supply")
c:dispatch(c:expect("equip"))
assert(c:read("queue/done/" .. id) == "ok\n" and not c:read("agent-routes.request"))
c.inventory.equipped[1], c.inventory.items[3] = gear(-7, 1072085, "b", 13), gear(1, 1072001, "a", 2)
local header = c:wait(function() return c:read("agent-routes.request") end)
c:write("agent-routes.result", header .. "G\t100\nend\n")
assert(operation(c, "shop_open").resume.id == id and c:count("equip") == 1)

-- 只有空部位异职业上衣能触发预警。选店回执与安全落点同拍到达，不被常驻巡检间隔挡住。
c = fixture()
c.inventory.capacities["1"] = 8
c.scene.monsters = { { object_id = 7, x = 20, y = 100, active = true } }
c:start(true)
c:advance(1200)
assert(not c:read("agent-routes.request"))
c.inventory.capacities["1"] = 7
header = c:wait(function() return c:read("agent-routes.request") end)
c.scene.monsters = {}
c:write("agent-routes.result", header .. "G\t100\nend\n")
c:dispatch(c:expect("equip"))
c.inventory.equipped[1], c.inventory.items[1] = gear(-7, 1072085, "b", 13), gear(1, 1072001, "a", 2)
assert(operation(c, "shop_open").resume.auto and c:read("equipment-proofs.log"))
