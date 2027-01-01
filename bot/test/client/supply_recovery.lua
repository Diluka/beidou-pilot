-- 自动补给在脚本中心翻页时中断。只有确定未支付才可重新盘点，不能靠等待超时猜付款结果。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local catalog = table.concat({
    "3\t2120000\t4\t1",
    "2000002\t100\t0\t300\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "2060000\t2000\t0\t0\t0\t0\t0",
    "2120000\t200\t0\t0\t0\t0\t0",
    "100\t11\t1\t4\t2000002\t2000003\t2060000\t2120000\t2",
    "ok\t42\t100000\t0\t0\t0\t1",
    "plain\t0\t2030000",
}, "\n") .. "\n"

for _, case in ipairs({
    "resume",
    "cleanup",
    "cleanup_stop",
    "unsafe",
    "depleted",
    "unknown",
    "stop",
    "replace",
    "scene",
    "floor",
}) do
    local c = Client.new()
    c:manage("hunt", "restock", "paid_travel", "sell_items")
    c:write("agent-supply.tsv", catalog)
    local actor = c.character
    actor.job, actor.mesos, actor.mesos_checksum_valid = 300, 9000, true
    actor.attack_profile = { family = "bow", weapon_id = 1452051, action_set = 3, move_action = 4 }
    actor.skills = {
        ["3001005"] = { level = 10, resource = { mpCon = 12, damage = 100, bulletCount = 2 } },
        ["3000002"] = { level = 8 },
    }
    c.inventory.capacities, c.inventory.equipped = { ["2"] = 24 }, { { slot = -11, item_id = 1452051 } }
    c.inventory.items = {
        { inventory_type = 2, slot = 1, item_id = 2000002, quantity = case == "unsafe" and 1 or 50 },
        { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 50 },
        { inventory_type = 2, slot = 3, item_id = 2060000, quantity = 1000 },
        { inventory_type = 2, slot = 4, item_id = 2120000, quantity = 9 },
        { inventory_type = 5, slot = 1, item_id = 5000001, quantity = 1 },
    }
    local cleanup = case == "cleanup" or case == "cleanup_stop"
    if cleanup then
        -- 没有药品或食物短缺，仅剩三格、有可卖回城卷，也会触发自动补给。
        c.inventory.capacities["2"] = 7
        c.inventory.items[4].item_id, c.inventory.items[5] = 2030000, nil
    end
    c.world.facing, c.attack_terrain = "Right", true
    c.scene.monsters = {
        {
            object_id = 7,
            template_id = 100100,
            x = 70,
            y = 100,
            active = true,
            can_fly = false,
            attack_rect = { left = 60, right = 80, top = 52, bottom = 100 },
        },
    }
    local hunt = {
        kind = "hunt",
        version = 1,
        request_id = "previous",
        character_id = 42,
        map_id = c.world.map_id,
        scene_generation = 1,
        hp_floor = 0.4,
        skill_id = 3001005,
    }
    if case == "scene" then c.world.scene_generation = 2 end
    if case == "floor" then actor.hp = 240 end
    c.dialog.dialog_open = true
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
                reason = case == "unsafe" and "dialog_closed" or "dialog_changed",
                map_id = hunt.map_id,
                scene_generation = 1,
            },
        },
    })
    c:advance(300)
    if case == "stop" then c:command("stop") end
    if case == "replace" then c:command("hunt", { id = "replacement", hp_floor = 0.5 }) end
    c:advance(300)
    c.dialog.dialog_open = false
    if cleanup or case == "resume" or case == "depleted" or case == "replace" then
        c:allow("skill", "move")
        local attack = c:expect("skill")
        assert(attack.skill_id == 3001005)
        c:dispatch(attack)
        c:advance(300)
        if case == "replace" then
            assert(c:read("targets.json"):find('"request_id":"replacement"'))
        else
            assert(c:read("targets.json"):find('"hp_floor":0.4'))
            actor.mesos = 9100
            c:advance(1500)
            assert(not c:read("agent-routes.request"), "安全库存下先打猎，不随金币变化频繁打断")
            if cleanup then
                local state = c:read("state.json")
                assert(state:find('"short":false') and state:find('"cleanup_candidates":1'), state)
            end
            if case == "cleanup_stop" then
                c:command("stop")
                c:advance(400)
                c:tick(31000)
                c:advance(1000)
                assert(not c:read("agent-routes.request"), "取消后不重启清包")
            elseif case == "depleted" then
                c.inventory.items[3].quantity = 1
            else
                c:tick(31000)
            end
            if case ~= "cleanup_stop" then c:wait(function() return c:read("agent-routes.request") end) end
        end
    elseif case == "unsafe" then
        c:advance(1000)
        assert(not c:read("agent-routes.request"))
        c:tick(31000)
        local header = c:wait(function() return c:read("agent-routes.request") end)
        assert(header:match("\tbatch\t100\n$"), "缺药时重新核价选店，不能丢掉原狩猎")
        c:write("agent-routes.result", header .. "G\t100\nT\t100\t800\ttown\nend\n")
        local travel = c:wait(function()
            local req = c:read("agent-routes.request")
            if req ~= header then return req end
        end)
        c:write("agent-routes.result", travel .. "G\t100\nT\t100\t800\ttown\nend\n")
        c:wait(function() return c:read("agent-operation.request") end)
        local next_trip = c:session(c.id).return_value
        assert(next_trip.operation.kind == "teleport" and next_trip.resume.previous.request_id == "previous")
    else
        c:advance(900)
        c:tick(31000)
        c:advance(500)
        assert(not c:read("targets.json"):find('"hp_floor":0.4') and not c:read("agent-operation.request"), case)
        if case == "stop" then assert(not c:read("agent-routes.request")) end
    end
end
