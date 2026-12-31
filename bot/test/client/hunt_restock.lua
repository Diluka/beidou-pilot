-- 续启时从原生交接取得自动补给暂停的狩猎。回城卷恰好 10 张，触发补货但仍安全。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local catalog = table.concat({
    "3\t2120000\t3\t1",
    "2000002\t100\t0\t300\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "2030000\t100\t0\t0\t0\t0\t0",
    "100\t11\t1\t3\t2000002\t2000003\t2030000\t2",
    "ok\t42\t100000\t0\t0\t0\t0",
}, "\n") .. "\n"

for _, case in ipairs({
    "resume",
    "stop",
    "replace",
    "disabled",
    "floor",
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
        { inventory_type = 2, slot = 3, item_id = 2030000, quantity = 10 },
    }
    local hunt = {
        kind = "hunt",
        version = 1,
        request_id = "old-hunt",
        character_id = 42,
        map_id = c.world.map_id,
        scene_generation = 1,
        hp_floor = 0.4,
        skill_id = 2001005,
    }
    if case == "disabled" then c:manage("restock", "paid_travel") end
    if case == "floor" then c.character.hp = 240 end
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
                status = case == "unknown" and "unknown" or "rejected",
                reason = case == "other" and "insufficient_mesos" or "wallet_changed",
                map_id = hunt.map_id,
                scene_generation = c.world.scene_generation,
            },
        },
    })
    c:advance(300)
    assert(c:count("skill") == 0, "对话没有关闭时不得攻击")
    if case == "stop" then c:command("stop") end
    if case == "replace" then c:command("hunt", { id = "newhunt", hp_floor = 0.5 }) end
    c:advance(200)
    c.dialog.dialog_open = false
    if case == "replace" then
        c:allow("skill")
        c:expect("skill")
        c:wait(function() return c:read("targets.json"):find('"request_id":"newhunt"') end)
    elseif case == "resume" or case == "depleted" then
        c:allow("skill")
        local first = c:expect("skill")
        assert(first.skill_id == 2001005 and c:read("events.jsonl"):find("wallet_changed", 1, true))
        c:dispatch(first)
        c.character.mesos = 9100
        c:advance(2200)
        assert(c:read("targets.json"):find('"hp_floor":0.4') and not c:read("agent-routes.request"))
        assert(not c:read("agent-operation.request") and c:count("release") == 0)
        if case == "depleted" then
            c.inventory.items[1].quantity = 1
            c:wait(function() return c:read("agent-routes.request") end)
        else
            c:command("stop")
        end
        assert(c:expect("release").token == first.token)
    else
        c:advance(700)
        assert(not c:read("targets.json"):find('"hp_floor":0.4'), case)
    end
end
