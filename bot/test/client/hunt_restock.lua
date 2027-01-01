-- 自动补给传送不通，改查普通路线。宠物食品不足，触发补货但人物仍安全。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local catalog = table.concat({
    "3\t2120000\t3\t1",
    "2000002\t100\t0\t300\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "2120000\t200\t0\t0\t0\t0\t0",
    "100\t11\t1\t3\t2000002\t2000003\t2120000\t2",
    "ok\t42\t100000\t0\t0\t0\t0",
}, "\n") .. "\n"

for _, case in ipairs({
    "resume",
    "stop",
    "replace",
    "disabled",
    "unsafe",
    "scene",
    "character",
    "unknown",
    "other",
    "depleted",
}) do
    local c = Client.new()
    c:write("agent-supply.tsv", catalog)
    c:manage("hunt", "restock", "paid_travel")
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.mesos, c.character.mesos_checksum_valid = 9000, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c.inventory.status, c.inventory.capacities = "ok", { ["2"] = 24 }
    c.inventory.equipped = { { slot = -11, item_id = 1382004 } }
    c.inventory.items = {
        { inventory_type = 2, slot = 1, item_id = 2000002, quantity = case == "unsafe" and 1 or 50 },
        { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 50 },
        { inventory_type = 2, slot = 3, item_id = 2120000, quantity = 9 },
        { inventory_type = 5, slot = 1, item_id = 5000001, quantity = 1 },
    }
    local hunt = {
        kind = "hunt",
        version = 1,
        request_id = "old-hunt",
        character_id = 42,
        map_id = c.world.map_id,
        scene_generation = 1,
        skill_id = 2001005,
    }
    if case == "disabled" then c:manage("restock", "paid_travel") end
    if case == "resume" then c.character.hp = 100 end
    if case == "scene" then c.world.scene_generation = 2 end
    if case == "character" then hunt.character_id = 43 end
    c.dialog.dialog_open = true
    c.world.facing = "Right"
    c.scene.monsters = {
        {
            object_id = 7,
            template_id = 100100,
            x = 60,
            y = 100,
            active = true,
            can_fly = false,
            attack_rect = { left = 48, right = 72, top = 70, bottom = 100 },
        },
    }
    c:start({
        agent_maintenance = true,
        agent_resume = {
            character_id = 42,
            previous_session = ("a"):rep(32),
            operation = { kind = "teleport", destination = 100 },
            resume = { kind = "supply", auto = true, origin = hunt.map_id, target = 100, npc = 11, previous = hunt },
            result = {
                ok = false,
                status = case == "unknown" and "unknown" or case == "other" and "rejected" or "blocked",
                reason = case == "other" and "management_disabled" or "teleport_blocked",
                map_id = hunt.map_id,
                scene_generation = 1,
            },
        },
    })
    c:advance(300)
    assert(c:count("skill") == 0, "对话没有关闭时不得攻击")
    if case == "stop" then c:command("stop") end
    if case == "replace" then c:command("hunt", { id = "newhunt" }) end
    c:advance(200)
    c.dialog.dialog_open = false
    local header
    if case ~= "stop" and case ~= "replace" and case ~= "unknown" and case ~= "other" and case ~= "scene" then
        header = c:wait(function() return c:read("agent-routes.request") end)
        assert(header:match("\tbatch\t100\n$"), header)
        -- 唯一商店只有这一条传送路线。应判为不可达，不得再次发起传送。
        c:write("agent-routes.result", header .. "G\t100\nT\t100\t800\ttown\nend\n")
    end
    if case == "replace" then
        c:allow("skill")
        c:expect("skill")
        c:wait(function() return c:read("targets.json"):find('"request_id":"newhunt"') end)
    elseif case == "resume" or case == "depleted" then
        c:allow("skill")
        local first = c:expect("skill")
        assert(first.skill_id == 2001005 and c:read("events.jsonl"):find('"agent/teleport"', 1, true))
        assert(c:read("events.jsonl"):find("partial_safe", 1, true))
        c:dispatch(first)
        c.inventory.items[1].quantity = 49
        c:advance(2200)
        assert(c:read("targets.json"):find('"request_id":"old-hunt"', 1, true))
        assert(c:read("targets.json"):find('"execution_id":"' .. c.id .. "-hunt-", 1, true))
        assert(c:read("agent-routes.request") == header)
        assert(not c:read("agent-operation.request") and c:count("release") == 0)
        if case == "depleted" then
            c.inventory.items[1].quantity = 1
            c:wait(function() return c:read("agent-routes.request") ~= header end)
        else
            c:command("stop")
        end
        assert(c:expect("release").token == first.token)
    else
        c:advance(700)
        assert(not c:read("targets.json"):find('"execution_id":"' .. c.id .. "-hunt-", 1, true), case)
        assert(c:count("skill") == 0, case)
    end
end
