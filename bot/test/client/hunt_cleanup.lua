-- 药弹足够时，回图后捡回几支箭不能再次抢占同一轮狩猎。真缺弹和实际满包仍要维护。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
for _, cause in ipairs({ "full", "ammo", "manual", "protected" }) do
    local c = Client.new()
    c:manage("hunt", "restock", "sell_items", "travel", "return_trip", "metrics")
    c:allow("skill", "move")
    c:write("agent-supply.tsv", table.concat({
        "3\t2120000\t3\t1",
        "2000002\t100\t0\t300\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "2330000\t800\t10\t0\t0\t0\t0\t1",
        "100000000\t11\t1\t3\t2000002\t2000003\t2330000\t10",
        "ok\t10000\t1000000\t0\t0\t0\t1",
        "arrow\t0\t2060000\t2061000",
    }, "\n") .. "\n")
    c.world.facing, c.attack_terrain = "Right", true
    local ch = c.character
    ch.job, ch.level, ch.mesos, ch.mesos_checksum_valid = 500, 14, 100000, true
    ch.attack_profile = { family = "gun", weapon_id = 1492000, action_set = 9, move_action = 4 }
    ch.skills = { ["5001003"] = { level = 1, resource = { mpCon = 4, range = 215, bulletCount = 2, damage = 61 } } }
    c.inventory.equipped, c.inventory.capacities = { { slot = -11, item_id = 1492000 } }, { ["2"] = 36 }
    local bag = c.inventory.items
    local function stack(slot, id, n) bag[slot] = { inventory_type = 2, slot = slot, item_id = id, quantity = n } end
    stack(1, 2000002, 100)
    stack(2, 2000003, 100)
    for i = 3, 16 do
        stack(i, 2330000, i == 3 and 744 or 800)
    end
    for i = 17, 31 do
        stack(i, 2049100, 1)
    end
    c.scene.monsters = {
        {
            object_id = 7,
            template_id = 100100,
            x = 88,
            y = 100,
            active = true,
            can_fly = false,
            attack_rect = { left = 78, right = 98, top = 70, bottom = 100 },
        },
    }
    c:start(true)
    c:advance(500)
    local id = c:command("hunt")
    c:dispatch(c:expect("skill"))
    for i = 1, 3 do
        stack(32, cause == "protected" and 2049100 or 2060000, i)
        c:advance(1100)
        stack(33, cause == "protected" and 2049100 or 2061000, 1)
        c:advance(1100)
        assert(not c:read("agent-routes.request") and c:read("targets.json"):find(id, 1, true), cause)
        assert(not c:read("hunt.jsonl"):find('"end_reason":"restock"'))
        if i < 3 then bag[33] = nil end
    end
    if cause == "ammo" then
        for i = 3, 16 do
            bag[i].quantity = 1
        end
    elseif cause == "manual" then
        c:command("supply")
    else
        for i = 34, 36 do
            stack(i, 2049100, 1)
        end
    end
    c:advance(1800)
    assert((c:read("agent-routes.request") ~= nil) == (cause ~= "protected"), cause)
end
