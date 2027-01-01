-- 只发一次狩猎。亲自走出猎场、补药、交接、返程中断；恢复靠现场，不能靠测试重发目标。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local outbound = "G\t100000000\nL\t103000000\t100000000\teast\t10,110\t\nend\n"
local back = "G\t103000000\nL\t100000000\t103000000\twest\t10,110\t\nend\n"
local catalog = table.concat({
    "3\t2120000\t2\t1",
    "2000002\t25\t0\t300\t0\t0\t0",
    "2000003\t25\t0\t0\t150\t0\t0",
    "100000000\t11\t1\t2\t2000002\t2000003\t2",
    "ok\t42\t100000\t0\t0\t0\t0",
}, "\n") .. "\n"

for _, case in ipairs({ "interrupted", "stop", "replace", "disabled", "normal", "combat", "late" }) do
    local c = Client.new()
    c:write("agent-supply.tsv", catalog)
    c:manage("hunt", "restock", "travel", "return_trip")
    c:allow("skill", "move", "shop_trade")
    c.world.facing = "Right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.mesos, c.character.mesos_checksum_valid = 100000, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c.inventory.status, c.inventory.capacities = "ok", { ["2"] = 24 }
    c.inventory.equipped = { { slot = -11, item_id = 1382004 } }
    local hp = { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 25 }
    c.inventory.items = { hp }
    for i = 2, 5 do
        c.inventory.items[i] = { inventory_type = 2, slot = i, item_id = 2000003, quantity = 25 }
    end
    c.terrain.portals = { { index = 3, name = "east", x = 10, y = 110, target_map_id = 100000000, type = 2 } }
    local mobs = {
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
    c.scene.monsters = mobs
    c:start(true)
    c:advance(500)
    local hunt = c:command(case == "combat" and "combat" or "hunt", {
        id = ("a"):rep(32),
        skill_id = 2001005,
        mode = case == "combat" and "area_continuous" or nil,
        region_left = case == "combat" and 0 or nil,
        region_top = case == "combat" and 0 or nil,
        region_right = case == "combat" and 300 or nil,
        region_bottom = case == "combat" and 200 or nil,
    })
    local function goal(id)
        local data = c:read("state.json"):match('"goals":(%b[])') or ""
        for row in data:gmatch("%b{}") do
            if row:find('"id":"' .. id .. '"', 1, true) then return row end
        end
        error(id .. " missing: " .. data)
    end
    c:dispatch(c:expect("skill"))
    hp.quantity = 1
    local last
    local function route(suffix, body, timeout)
        local header = c:wait(function()
            local h = c:read("agent-routes.request")
            if h ~= last then return h end
        end, timeout)
        assert(header:find(suffix .. "\n", 1, true), header)
        c:write("agent-routes.result", header .. body)
        last = header
    end
    route("batch\t100000000", outbound)
    route("full\t100000000", outbound)
    route("quote\t100000000\t103000000", back)
    c:wait(function() return c.held[1] == "up" end)
    assert(goal("primary"):find('"blocked_by":"upkeep"') and goal("primary"):find(hunt, 1, true))
    if case ~= "combat" then
        -- Web 和 pilot 用同一个进度契约；若少了 version，会把整条挂起中的狩猎过滤掉。
        local progress = assert(c:read("targets.json"):match('"hunt":(%b{})'))
        assert(progress:find('"request_id":"' .. hunt .. '"') and progress:find('"phase":"paused"'))
        for _, field in ipairs({ "version", "count", "skill_id", "target_id", "attacks", "hits" }) do
            assert(progress:find('"' .. field .. '":%d+'), field .. " missing: " .. progress)
        end
    end
    local attacks = c:count("skill")
    c.terrain.portals = { { index = 4, name = "west", x = 10, y = 110, target_map_id = 103000000, type = 2 } }
    c.scene.monsters, c.scene.npcs = {}, { { template_id = 11, object_id = 55, name = "商人", x = 10, y = 100 } }
    c:enter(100000000, 10, 100)
    route("full\t103000000", back)
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local function handoff(kind, result)
        c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
        local session = c:session(c.id)
        local h = session.return_value
        assert(session.control_released and h.operation.kind == kind, h.operation.kind)
        h.previous_session, h.result = c.id, result
        result.ok, result.map_id, result.scene_generation = true, c.world.map_id, c.world.scene_generation
        c:write("agent-operation.request", "")
        c:start({ agent_maintenance = true, agent_resume = h, handoff_from = c.id })
    end
    local rows = { { index = 0, item_id = hp.item_id, unit_price = 300, raw_price = 300, bundle_quantity = 1 } }
    local ref = "0x100:0xaa:0x0"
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
    handoff(
        "shop_open",
        { shop = { npc_id = 11, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = rows } }
    )
    local purchased, orders = 0, 0
    while purchased < 99 do
        orders = orders + 1
        local buy = c:expect("shop_trade", orders)
        assert(not buy.selling and buy.item_id == hp.item_id and buy.count > 0 and purchased + buy.count <= 99)
        c:feedback(buy, { dispatched = true, shop_quote = buy.price, session_id = c.id })
        purchased, c.character.mesos = purchased + buy.count, c.character.mesos - buy.price * buy.count
        hp.quantity = math.min(25, 1 + purchased)
        for i = 6, 8 do
            local count = math.min(25, 1 + purchased - (i - 5) * 25)
            if count > 0 then
                c.inventory.items[i] = { inventory_type = 2, slot = i, item_id = hp.item_id, quantity = count }
            end
        end
    end
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    c.shop.open = false
    handoff("shop_close", {})
    if case ~= "normal" then
        route("full\t103000000", "error\tnative_observation_timeout\n")
        c:advance(1200)
        assert(c:count("skill") == attacks and #c.held == 0)
        assert(goal("primary"):find('"blocked_by":"return_trip"') and goal("primary"):find(hunt, 1, true))
        assert(goal("return_trip"):find('"reason":"retry_pending"'))
        if case == "stop" then
            local stop = c:command("stop", { if_request_id = hunt, session_id = c.id, character_id = c.character.id })
            c:wait(function() return c:read("queue/done/" .. stop) end)
        elseif case == "replace" then
            local move = c:command("move", { move_kind = "npc", target = "商人" })
            c:wait(function() return c:read("queue/done/" .. move) end)
        elseif case == "disabled" then
            c:manage("restock", "travel", "return_trip")
            c:advance(500)
            c:manage("hunt", "restock", "travel", "return_trip")
        end
    end
    if case == "normal" or case == "interrupted" or case == "combat" or case == "late" then
        if case ~= "late" then
            route("full\t103000000", back, 15000)
            c:wait(function() return c.held[1] == "up" end)
        end
        assert(c:count("skill") == attacks)
        c.scene.monsters, c.scene.npcs = mobs, {}
        c:enter(103000000, 10, 100)
        assert(c:expect("skill", attacks + 1).skill_id == 2001005)
        c:advance(1500)
        assert(goal("primary"):find('"state":"running"') and goal("primary"):find(hunt, 1, true) and c.commands == 1)
        if case == "late" then assert(not c:read("agent-routes.request")) end
        local stop = c:command("stop", { if_request_id = hunt, session_id = c.id, character_id = c.character.id })
        c:wait(function() return c:read("queue/done/" .. stop) end)
        c:advance(1500)
        assert(not c:read("state.json"):find(hunt, 1, true) and #c.held == 0)
    else
        c:advance(16000)
        assert(#c.held == 0 and c:count("skill") == attacks and not c:read("agent-routes.request"), case)
    end
    assert(c:count("shop_trade") == orders and c:read("agent-operation.request") == "")
end
