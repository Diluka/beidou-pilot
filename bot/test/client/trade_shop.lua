-- 正式维护包的商店交易闭环：shop_open 交接后的真实 shop_trade 成交与拒绝不重放。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local catalog = table.concat({
    "3\t2120000\t4\t1",
    "2000001\t100\t0\t150\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "2030000\t100\t0\t0\t0\t0\t0",
    "2060000\t2000\t0\t0\t0\t0\t0",
    "100\t11\t1\t4\t2000001\t2000003\t2030000\t2060000\t2",
    "ok\t42\t100000\t0\t0\t0\t0",
}, "\n") .. "\n"

local function run(mode)
    local c = Client.new()
    c:manage("restock")
    c:write("agent-supply.tsv", catalog)
    c.world.map_id, c.world.scene_generation = 100, 7
    c.character.job, c.character.mesos, c.character.mesos_checksum_valid = 300, 9000, true
    c.character.str, c.character.dex, c.character.int, c.character.luk = 30, 30, 4, 4
    c.inventory.status, c.inventory.capacities = "ok", { ["2"] = 24, ["4"] = 24 }
    c.inventory.equipped, c.inventory.unavailable = { { slot = -11, item_id = 1452000 } }, {}
    c.inventory.items = {
        { inventory_type = 2, slot = 1, item_id = 2000001, quantity = 1 },
        { inventory_type = 4, slot = 1, item_id = 4000016, quantity = 200 },
    }
    c.scene.npcs = { { template_id = 11, object_id = 55, x = 10, y = 100 } }
    c.shop = {
        status = "ok",
        open = true,
        npc_id = 11,
        busy = false,
        buy_tab_index = 0,
        window = { instance_ref = "0x500:0xaa:0x0" },
        unavailable = {},
        buy_items = {
            { index = 0, item_id = 2060000, unit_price = 1, raw_price = 1, bundle_quantity = 1 },
            { index = 1, item_id = 2000001, unit_price = 160, raw_price = 160, bundle_quantity = 1 },
        },
    }
    c:allow("shop_trade")
    local live = {
        npc_id = 11,
        open = true,
        busy = false,
        buy_tab_index = 0,
        window_ref = "0x500:0xaa:0x0",
        buy_items = c.shop.buy_items,
    }
    local job = ("b"):rep(32)
    c:start({
        agent_maintenance = true,
        agent_resume = {
            character_id = 42,
            previous_session = string.rep("a", 32),
            operation = { kind = "shop_open", npc_id = 11 },
            resume = { kind = "supply", id = job, target = 100, npc = 11, pet_reason = "absent" },
            result = { ok = true, scene_generation = 7, map_id = 100, shop = live },
        },
    })
    local trade = c:expect("shop_trade")
    assert(trade.item_id == 2060000 and trade.count > 0 and trade.price == 1)
    local pending = assert(c:read("agent-trade.receipt.lua"), "派发前必须先落交易收据")
    if mode == "reject" then
        c:feedback(trade, { effect = "rejected", reason = "shop_item_changed", session_id = c.id })
        c:advance(100)
        assert(c:count("shop_trade") == 1, "拒绝后不能重放同一笔")
        assert(not c:read("agent-trade.receipt.lua"), "拒绝回执后必须撤下收据")
    elseif mode == "unknown" then
        c:feedback(trade, { dispatched = true, shop_quote = 1, session_id = c.id })
        -- 定向停手不拥有补给作业，不能撤销在途交易。
        local stop = c:command("stop", { if_request_id = job, session_id = c.id, character_id = c.character.id })
        c:advance(300)
        assert(c:read("queue/rejected/" .. stop) == "rejected=target_changed\n")
        c:advance(2200)
        assert(c:count("shop_trade") == 1, "未确认超时不能重放同一笔")
        assert(c:read("agent-trade.receipt.lua") == pending, "未确认必须保留收据防止重放")
        assert(c:read("state.json"):find("trade_unconfirmed", 1, true), "必须报告未确认")
    else
        c:feedback(trade, { dispatched = true, shop_quote = 1, session_id = c.id })
        c.inventory.items[#c.inventory.items + 1] =
            { inventory_type = 2, slot = 3, item_id = trade.item_id, quantity = trade.count }
        c:advance(500)
        assert(
            c:read("agent-trade.receipt.lua") == pending and c:count("shop_trade") == 1,
            "钱包未变，不能结算"
        )
        c.character.mesos = c.character.mesos - trade.count * trade.price
        c:advance(100)
        assert(c:count("shop_trade") == 1, "成功回执后不能重放同一笔")
        assert(not c:read("agent-trade.receipt.lua"), "成功回执后必须撤下收据")
    end
    assert(#pending > 0)
end

run("success")
run("reject")
run("unknown")
