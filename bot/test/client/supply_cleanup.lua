-- 玩家主动补给：空间宽裕也要处理闲置物资，充值类的报价是整组金额，不是单枚售价。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("restock", "sell_items")
c:allow("shop_trade")
c.world.map_id = 100
c.character.job, c.character.mesos, c.character.mesos_checksum_valid = 200, 9000, true
c.inventory.status, c.inventory.capacities = "ok", { ["2"] = 32, ["3"] = 24, ["4"] = 24 }
c.inventory.equipped = {}
c.inventory.items = {
    { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 400 },
    { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 400 },
    { inventory_type = 2, slot = 3, item_id = 2030000, quantity = 20 },
    { inventory_type = 2, slot = 4, item_id = 2070006, quantity = 50 },
    { inventory_type = 2, slot = 5, item_id = 2330003, quantity = 1600 },
    { inventory_type = 2, slot = 9, item_id = 2330000, quantity = 60 },
    { inventory_type = 2, slot = 6, item_id = 2044901, quantity = 2 },
    { inventory_type = 2, slot = 7, item_id = 2049100, quantity = 3 },
    { inventory_type = 2, slot = 8, item_id = 2022182, quantity = 5 },
    { inventory_type = 3, slot = 1, item_id = 3010063, quantity = 1 },
    { inventory_type = 3, slot = 2, item_id = 3010063, quantity = 1 },
}
c.scene.npcs = { { template_id = 11, object_id = 55, x = 10, y = 100 } }
c:write("agent-supply.tsv", table.concat({
    "3\t2120000\t2\t1",
    "2000002\t100\t0\t300\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "100\t11\t1\t2\t2000002\t2000003\t18",
    "ok\t10000\t1000000\t0\t0\t0\t6",
    "ammo\t0\t2070006\t20000\t26",
    "ammo\t0\t2330003\t1500\t19",
    "ammo\t0\t2330000\t250\t10",
    "plain\t0\t2030000\t2044901\t2049100\t3010063",
    "2022182\t0\tstat=1",
    "2000002\t0\thp=300",
}, "\n") .. "\n")
c:start(true)
c:advance(500)
assert(not c:read("agent-routes.request"))
local id = c:command("supply", { id = ("e"):rep(32) })
local header = c:wait(function() return c:read("agent-routes.request") end)
assert(c:read("queue/done/" .. id) == "ok\n")
c:write("agent-routes.result", header .. "G\t100\nend\n")
local function handoff(kind, live)
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local session = c:session(c.id)
    local result = session.return_value
    assert(session.control_released and result.operation.kind == kind and result.resume.id == id)
    result.previous_session = c.id
    result.result = { ok = true, scene_generation = 1, map_id = 100, shop = live }
    c:write("agent-operation.request", "")
    c:start({ agent_maintenance = true, agent_resume = result, handoff_from = c.id })
end
local ref = "0x500:0xaa:0x0"
c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
c.shop = {
    status = "ok",
    open = true,
    npc_id = 11,
    busy = false,
    buy_tab_index = 0,
    window = { instance_ref = ref },
    unavailable = {},
    buy_items = { { index = 0, item_id = 2030000, unit_price = 400, raw_price = 400, bundle_quantity = 1 } },
}
handoff(
    "shop_open",
    { npc_id = 11, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = c.shop.buy_items }
)
for index, sale in ipairs({
    { 2030000, 3, 20, 200, 4000 },
    { 2070006, 4, 50, 20040, 20041 },
    { 2330003, 5, 1600, 2460, 2450 },
    { 2330000, 9, 60, 268, 269 },
    { 2044901, 6, 2, 1, 2 },
    { 3010063, 2, 1, 1, 1 },
}) do
    local op = c:expect("shop_trade", index)
    assert(op.selling and op.item_id == sale[1] and op.target == sale[2] and op.count == sale[3])
    c:feedback(op, { dispatched = true, shop_quote = sale[4], session_id = c.id })
    for i, row in ipairs(c.inventory.items) do
        if row.item_id == op.item_id and row.slot == op.target then
            table.remove(c.inventory.items, i)
            break
        end
    end
    c:advance(100)
    assert(c:read("agent-trade.receipt.lua") and c:count("shop_trade") == index)
    local before = c.character.mesos
    if sale[1] // 10000 == 207 or sale[1] // 10000 == 233 then
        -- 原槽已空，但若钱包只增加了窗口显示值，仍不能认作北斗实际到账。
        c.character.mesos = before + sale[4]
        c:advance(200)
        assert(c:read("agent-trade.receipt.lua") and c:count("shop_trade") == index)
    end
    c.character.mesos = before + sale[5]
    c:wait(function() return not c:read("agent-trade.receipt.lua") end)
end
c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
c.shop.open = false
handoff("shop_close")
c:advance(2400)
local events = c:read("events.jsonl")
assert(events:find('"request_id":"' .. id .. '"') and events:find('"proceeds":26763'), events)
assert(events:find('"ammo_quote":20040') and events:find('"proceeds":20041') and events:find('"proceeds":269'))
assert(c:count("shop_trade") == 6 and #c.inventory.items == 5, "无卷也不能再买回来")
assert(c:read("agent-routes.request") == header and not c:read("agent-trade.receipt.lua"))

-- 另起空卷库存，不继承上一次补给的短缺去重；即使旧货单中还列着通用卷也不应采购。
local empty = Client.new()
empty:manage("restock", "sell_items")
empty.world.map_id = 100
empty.character.mesos, empty.character.mesos_checksum_valid = 9000, true
empty.inventory.capacities, empty.inventory.equipped = { ["2"] = 24 }, {}
empty.inventory.items = {
    { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 400 },
    { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 400 },
}
empty:write("agent-supply.tsv", table.concat({
    "3\t2120000\t3\t1",
    "2000002\t100\t0\t300\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "2030000\t100\t0\t0\t0\t0\t0",
    "100\t11\t1\t3\t2000002\t2000003\t2030000\t2",
    "ok\t10000\t1000000\t0\t0\t0\t1",
    "plain\t0\t2030000",
}, "\n") .. "\n")
empty:start(true)
empty:advance(2400)
assert(empty:read("state.json"):find('"short":false') and not empty:read("agent-routes.request"))
local request = empty:command("supply")
empty:advance(1200)
assert(empty:read("queue/done/" .. request) == "ok\n" and empty:read("events.jsonl"):find(request, 1, true))
assert(not empty:read("agent-routes.request") and not empty:read("agent-operation.request"))
assert(empty:count("shop_trade") == 0)
