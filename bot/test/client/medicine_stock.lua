-- 升级使商店推荐药变化，已有的红药和白药仍够用；真正缺药时跨预警线继续补货。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("restock", "manuals", "sell_items")
c:allow("shop_trade")
c.world.map_id = 100
c.character.job, c.character.level = 0, 4
c.character.hp, c.character.max_hp = 96, 96
c.character.mp, c.character.max_mp = 50, 50
c.character.mesos, c.character.mesos_checksum_valid = 50000, true
c.inventory.capacities, c.inventory.equipped = { ["2"] = 24, ["4"] = 24, ["5"] = 24 }, {}
c.ui = { status = "ok", windows = {} }
c.scene.npcs = { { template_id = 11, object_id = 55, x = 10, y = 100 } }
local items = c.inventory.items
local function add(id, quantity)
    items[#items + 1] = { inventory_type = 2, slot = #items + 1, item_id = id, quantity = quantity }
end
for _ = 1, 4 do
    add(2010000, 100)
end
add(2000000, 10)
add(2000016, 10)
add(2000018, 100)
add(2430033, 30)
c:write("agent-redeem.last.lua", ("return {next_at=%d, session='previous'}\n"):format(os.time() + 300))
c:write("agent-supply.tsv", table.concat({
    "3\t2120000\t5\t1",
    "2000000\t100\t0\t50\t0\t0\t0",
    "2000016\t100\t0\t300\t0\t0\t0",
    "2000018\t100\t0\t0\t300\t0\t0",
    "2010000\t100\t0\t30\t0\t0\t0",
    "2010001\t100\t0\t100\t0\t0\t0",
    "100\t11\t1\t3\t2000000\t2010000\t2010001\t2",
    "ok\t10000\t1000000\t0\t0\t0\t2",
    "2010000\t0\thp=30",
    "2000000\t0\thp=50",
}, "\n") .. "\n")
c:start(true)
c:advance(1500)
c.character.level, c.character.hp, c.character.max_hp = 5, 108, 108
c:advance(2500)
local report = c:read("state.json")
assert(report:find('"short":false') and report:find('"hp_have":20') and report:find('"cleanup_candidates":0'), report)
assert(tonumber(report:match('"hp_backup":(%d+)')) == 400 * 30 // 44, report)
assert(not c:read("agent-routes.request") and not c:read("agent-operation.request"))

-- 升到 140 HP，红药也不能单次补足日常缺口，不能靠四组苹果冒充应急药。
c.character.level, c.character.hp, c.character.max_hp = 7, 140, 140
local route = c:wait(function() return c:read("agent-routes.request") end)
c:write("agent-routes.result", route .. "G\t100\nend\n")
local function handoff(kind, shop)
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local session = c:session(c.id)
    local out = session.return_value
    assert(session.control_released and out.operation.kind == kind and out.resume.auto)
    out.previous_session = c.id
    out.result = { ok = true, map_id = 100, scene_generation = 1, shop = shop }
    c:write("agent-operation.request", "")
    c:start({ agent_maintenance = true, agent_resume = out, handoff_from = c.id })
end
c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
local ref = "0x500:0xaa:0x0"
local rows = {
    { index = 0, item_id = 2000000, unit_price = 50, raw_price = 50, bundle_quantity = 1 },
    { index = 1, item_id = 2010001, unit_price = 106, raw_price = 106, bundle_quantity = 1 },
}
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
handoff("shop_open", { npc_id = 11, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = rows })
for index, quantity in ipairs({ 10, 80 }) do
    local buy = c:expect("shop_trade", index)
    assert(not buy.selling and buy.item_id == 2010001 and buy.count == quantity)
    c:feedback(buy, { dispatched = true, shop_quote = 106, session_id = c.id })
    c.character.mesos = c.character.mesos - 106 * quantity
    if index == 1 then
        add(2010001, 10)
    else
        items[9].quantity = 90
    end
end
c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
c.shop.open = false
handoff("shop_close")
c:advance(1500)
-- 现金栏不能证明没有宠物，食品状态未知；两栏药均已达到目标，可以安全恢复。
assert(c:read("events.jsonl"):find('"status":"partial_safe"'))
assert(c:read("state.json"):find('"hp_have":100') and c:read("state.json"):find('"hp_target":100'))
items[9].quantity = 89
c:advance(2500)
report = c:read("state.json")
assert(report:find('"hp_have":99') and report:find('"short":false'), report)
assert(c:count("shop_trade") == 2 and c:read("agent-routes.request") == route)
