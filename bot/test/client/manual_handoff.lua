-- 正式维护包的指导书交接续启：成功回执核销原凭证，不重复发起同一笔。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:write(
    "config.conf",
    "manage_advance=0\nmanage_ap=0\nmanage_sp=0\nmanage_rewards=0\nmanage_refuge=0\nmanage_restock=0\nmanage_manuals=0\n"
)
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
