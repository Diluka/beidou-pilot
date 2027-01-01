-- 正式维护包的指导书交接续启：成功回执核销原凭证，不重复发起同一笔。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("sell_items")
c:write("agent-redeem.receipt.lua", "return {session='old-session',character_id=42,count=10,created_at=1}\n")
c.world.map_id, c.world.scene_generation = 100, 7
c.character.status, c.character.mesos, c.character.mesos_checksum_valid = "ok", 50000, true
c.character.str, c.character.dex, c.character.int, c.character.luk = 30, 30, 4, 4
c.inventory.status, c.inventory.capacities, c.inventory.unavailable = "ok", { ["2"] = 24 }, {}
c.inventory.equipped = { { slot = -11, item_id = 1452000 } }
c.inventory.items = { { inventory_type = 2, slot = 1, item_id = 2430033, quantity = 30 } }
c:start({
    agent_maintenance = true,
    agent_resume = {
        character_id = 42,
        previous_session = "old-session",
        operation = { kind = "redeem", count = 10 },
        resume = {
            kind = "supply",
            id = "manual",
            target = 100,
            origin = 100,
            npc = 11,
            shop_permission = "sell_items",
            pet_reason = "absent",
        },
        result = { ok = true, status = "redeemed", count = 10, map_id = 100, scene_generation = 7 },
    },
})
c:advance(100)
assert(not c:read("agent-redeem.receipt.lua"), "指导书成功回执后必须核销凭证")
local cooldown = assert(load(assert(c:read("agent-redeem.last.lua")), "cooldown", "t", {}))()
assert(cooldown.session == "old-session" and cooldown.next_at == os.time() + 300)
assert(c:read("state.json"):find("redeemed", 1, true), "必须保留指导书交接结果")

-- 没有狩猎样本时，缺药仍按原来的四组目标。用实际三栏余量决定首批，不能预支扣书腾出的格子。
local function arrive(free, stone, ticket, books)
    local bot = Client.new()
    bot:manage("manuals", "restock")
    bot.world.map_id = 100
    bot.character.mesos, bot.character.mesos_checksum_valid = 500000, true
    bot.inventory.capacities = { ["2"] = free + 1, ["4"] = 1, ["5"] = 1 }
    bot.inventory.equipped = {}
    bot.inventory.items = { { inventory_type = 2, slot = 1, item_id = 2430033, quantity = books } }
    if stone then
        table.insert(bot.inventory.items, { inventory_type = 4, slot = 1, item_id = 4006001, quantity = stone })
    end
    if ticket then
        table.insert(bot.inventory.items, { inventory_type = 5, slot = 1, item_id = 5451000, quantity = ticket })
    end
    bot.ui = { status = "ok", windows = {} }
    bot.scene.npcs = { { template_id = 11, object_id = 55, x = 10, y = 100 } }
    bot:write("agent-supply.tsv", table.concat({
        "3\t2120000\t4\t1",
        "2000002\t100\t0\t300\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "2000016\t100\t0\t300\t0\t0\t0",
        "2000018\t100\t0\t0\t300\t0\t0",
        "100\t11\t1\t2\t2000002\t2000003\t2",
        "ok\t10000\t1000000\t0\t0\t0\t0",
    }, "\n") .. "\n")
    bot:start({
        agent_maintenance = true,
        agent_resume = {
            character_id = 42,
            previous_session = ("b"):rep(32),
            operation = { kind = "teleport", destination = 100 },
            resume = { kind = "supply", target = 100, npc = 11, id = "books" },
            result = { ok = true, map_id = 100, scene_generation = 1 },
        },
    })
    bot:wait(function() return bot:read("agent-operation.request") == bot.id .. "\n" end)
    local out = bot:session(bot.id).return_value
    assert(out.resume.id == "books")
    return out, bot
end

assert(arrive(12, nil, nil, 80).operation.count == 40)
assert(arrive(12, nil, nil, 7).operation.count == 7)
assert(arrive(5, nil, nil, 80).operation.count == 20)
assert(arrive(12, 77, nil, 80).operation.count == 11)
assert(arrive(12, nil, 83, 80).operation.count == 17)
assert(arrive(2, nil, nil, 1).operation.kind == "shop_open")

for _, status in ipairs({ "rejected", "unconfirmed" }) do
    local out, bot = arrive(12, nil, nil, 80)
    local pending = assert(bot:read("agent-redeem.receipt.lua"))
    out.previous_session = bot.id
    out.result = { ok = false, status = status, map_id = 100, scene_generation = 1 }
    bot:write("agent-operation.request", "")
    bot:start({ agent_maintenance = true, agent_resume = out, handoff_from = bot.id })
    bot:advance(500)
    assert(bot:read("agent-operation.request") == "" and bot:count("shop_trade") == 0)
    if status == "rejected" then
        assert(not bot:read("agent-redeem.receipt.lua") and bot:read("agent-routes.request"))
    else
        assert(bot:read("agent-redeem.receipt.lua") == pending and not bot:read("agent-routes.request"))
        assert(bot:read("events.jsonl"):find("redeem_unconfirmed", 1, true))
    end
end
