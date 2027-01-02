-- 故障重登不重发命令。只带猎令偏好，由新会话按当前角色、库存和地图决定下一段。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local home, town = 103000000, 100000000
local function mage()
    local c = Client.new()
    c:manage("hunt", "return_trip", "travel")
    c.shop = { open = false }
    c.world.facing = "Right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c:write("agent-supply.tsv", table.concat({
        "3\t2120000\t2\t1",
        "2000002\t100\t0\t300\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "100000000\t11\t1\t2\t2000002\t2000003\t2",
        "ok\t42\t100000\t0\t0\t0\t0",
    }, "\n") .. "\n")
    c.character.mesos, c.character.mesos_checksum_valid = 100000, true
    c.inventory.status, c.inventory.capacities = "ok", { ["2"] = 24 }
    c.inventory.equipped = { { slot = -11, item_id = 1382004 } }
    c.inventory.items = {
        { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 100 },
        { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 100 },
    }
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
    return c
end

local function stop(c, id)
    return c:command("stop", { if_request_id = id, session_id = c.id, character_id = c.character.id })
end

local function blocked(change)
    local c = mage()
    c.scene.monsters_complete = false
    c:start(true)
    c:advance(500)
    local id = c:command(
        "hunt",
        { id = ("a"):rep(32), map_id = home, skill_id = 2001005, mob_ids = "100100,100101", avoid_damage = 0 }
    )
    c:wait(function() return c:read("queue/done/" .. id) end)
    c.dialog.dialog_open, c.dialog.npc_id, c.dialog.dialog_address = true, 9000040, "0x104"
    -- 没有选到可执行动作时，持有猎令也不应计入关窗超时。
    c:advance(12000)
    assert(c:session(c.id).status == "running" and not c:read("state.json"):find('"dialog_recovery"'))
    c.scene.monsters_complete = true
    c:advance(9000)
    if change == "disable" then
        c:manage("travel")
    elseif change then
        change(c, id)
    end
    c:advance(2500)
    local ended = c:session(c.id)
    if change == stop or change == "disable" then
        assert(ended.status == "running" and c:read("state.json"):find('"kind":"idle"'))
        return
    end
    assert(ended.return_reason == "dialog_blocked" and ended.control_released)
    return ended.return_value.restart_hunt, id
end

local saved, id = blocked()
assert(saved, "残窗放键后丢失原猎令")
local expected = {
    request_id = id,
    character_id = 42,
    map_id = home,
    management = "hunt,return_trip,travel:0",
    skill_id = 2001005,
    mob_ids = "100100,100101",
    avoid_damage = false,
}
for k, v in pairs(saved) do
    assert(expected[k] == v, k)
end
for k, v in pairs(expected) do
    assert(saved[k] == v, k)
end
assert(not blocked(stop))
assert(not blocked(function(c, target)
    -- 子会话已停、主控还在等放键。最后一拍仍能按原编号撤令。
    c:wait(function() return not c:session("lib.movement.executor") end)
    assert(c:session(c.id).status == "running")
    local cancel = stop(c, target)
    c:wait(function() return c:read("queue/done/" .. cancel) end)
end))
assert(not blocked("disable"))

for _, case in ipairs({ "stop", "replace", "revision", "character", "trade", "return", "catalog", "loading" }) do
    local c = mage()
    c.world.scene_generation = 9
    if case == "revision" then c:manage("hunt") end
    if case == "character" then c.character.id = 43 end
    if case == "trade" then c:write("agent-trade.receipt.lua", 'return {session="old"}') end
    if case == "catalog" then c:write("agent-supply.tsv", "") end
    if case == "return" then
        c:enter(town, 10, 100)
        c.terrain.portals = { { index = 4, name = "west", x = 10, y = 110, target_map_id = home, type = 2 } }
        c:allow("move")
    end
    c:start({ agent_maintenance = true, restart_hunt = saved, supply_error = case == "catalog" and "missing" or nil })
    if case == "loading" then c.world.ready = false end
    if case == "stop" then
        local cancel = stop(c, id)
        c:wait(function() return c:read("queue/done/" .. cancel) end)
    elseif case == "loading" then
        c:advance(400)
        c.world.ready = true
        c:allow("skill")
        c:expect("skill")
    elseif case == "replace" then
        local next_id = c:command("hunt", { id = "replacement", map_id = home, mob_ids = "100102" })
        c:wait(function() return c:read("queue/done/" .. next_id) end)
    elseif case == "return" then
        local header = c:wait(function() return c:read("agent-routes.request") end)
        assert(header:match("full\t103000000\n$"), header)
        c:write("agent-routes.result", header .. "G\t103000000\nL\t100000000\t103000000\twest\t10,110\t\nend\n")
        c:wait(function() return c.held[1] == "up" end)
        c:enter(home, 10, 100)
        c:allow("skill")
        c:dispatch(c:expect("skill"))
        c:wait(function()
            local view = c:read("targets.json")
            return view:find('"request_id":"' .. id .. '"', 1, true)
                and view:find('"execution_id":"' .. c.id .. "-hunt-", 1, true)
        end)
        local cancel = stop(c, id)
        c:wait(function() return c:read("queue/done/" .. cancel) end)
    end
    c:advance(1200)
    if case == "trade" then assert(c:read("state.json"):find("trade_unconfirmed")) end
    assert(not c:read("agent-operation.request"))
end

-- 转职收据仍是同会话交接；只有原猎令可供故障重登使用。
do
    local c = mage()
    c:write("management.state", "target_job=222\nmanage_advance=1\nmanage_hunt=1\n")
    c.scene.monsters, c.scene.monsters_complete = {}, false
    c:start(true)
    c:advance(300)
    c:command("hunt", { id = id, skill_id = 2001005 })
    c:wait(function() return c:read("queue/done/" .. id) end)
    c.character.level, c.scene.monsters_complete = 30, true
    c:wait(function() return c:read("advance.request") == c.id .. "\n" end)
    local ended = c:session(c.id)
    assert(ended.return_reason == "advance_handoff" and ended.control_released)
    local intent = assert(ended.return_value.restart_hunt)
    assert(intent.request_id == id and intent.management == "hunt,advance:222" and intent.avoid_damage)
    assert(not intent.scene_generation and not intent.job)
end

local function stock(hp)
    local c = mage()
    c:manage("hunt", "restock", "paid_travel")
    c.inventory.items[1].quantity = hp
    return c
end

-- 重登后的挂起猎令也能先兑换指导书，或清包卖货。只有付费途径时继续等。
for _, path in ipairs({ "none", "sale", "book" }) do
    local c = stock(1)
    c:manage("hunt", "restock", "sell_items", "manuals")
    c.scene.monsters = {}
    c.character.mesos = 0
    c.ui = { status = "ok", windows = {} }
    c.inventory.capacities = { ["2"] = path == "sale" and 6 or 24, ["4"] = 24, ["5"] = 24 }
    c:write("agent-supply.tsv", table.concat({
        "3\t2120000\t4\t1",
        "2000002\t100\t0\t300\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "2000016\t100\t0\t300\t0\t0\t0",
        "2000018\t100\t0\t0\t300\t0\t0",
        "103000000\t11\t1\t2\t2000002\t2000003\t2",
        "ok\t42\t100000\t0\t0\t0\t1",
        "plain\t0\t2030000",
    }, "\n") .. "\n")
    if path ~= "none" then
        local item = path == "book" and 2430033 or 2030000
        c.inventory.items[3] = { inventory_type = 2, slot = 3, item_id = item, quantity = 2 }
    end
    c:start({
        agent_maintenance = true,
        restart_hunt = {
            character_id = 42,
            request_id = id,
            map_id = home,
            skill_id = 2001005,
            management = "hunt,restock,sell_items,manuals:0",
        },
    })
    c:advance(1500)
    if path == "book" then
        assert(c:read("agent-operation.request"), "零金币不应挡住兑换")
        assert(c:session(c.id).return_value.operation.kind == "redeem")
    elseif path == "sale" then
        assert(c:read("agent-routes.request"), "零金币不应挡住清包")
    else
        assert(not c:read("agent-routes.request") and not c:read("agent-operation.request"))
        assert(c:read("state.json"):find("insufficient_mesos"))
    end
    assert(c:count("shop_trade") == 0 and c:count("skill") == 0)
end

-- 狩猎中实际缺药引发自动传送。重登后按库存决定，不重放旧传送。
do
    local c = stock(100)
    c:allow("skill")
    c:start(true)
    c:advance(300)
    c:command("hunt", { id = id, skill_id = 2001005 })
    c:dispatch(c:expect("skill"))
    c.inventory.items[1].quantity = 1
    local last
    for _, kind in ipairs({ "batch", "full" }) do
        local header = c:wait(function()
            local h = c:read("agent-routes.request")
            if h ~= last then return h end
        end)
        assert(header:find(kind .. "\t100000000\n", 1, true), header)
        c:write("agent-routes.result", header .. "G\t100000000\nT\t100000000\t800\ttown\nend\n")
        last = header
    end
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local ended = c:session(c.id)
    assert(ended.return_reason == "agent_handoff" and ended.control_released)
    assert(ended.return_value.operation.kind == "teleport" and ended.return_value.resume.auto)
    local intent = assert(ended.return_value.restart_hunt)
    assert(intent.request_id == id and not intent.operation and not intent.scene_generation)
    for _, quantity in ipairs({ 1, 100 }) do
        local next_bot = stock(quantity)
        next_bot:start({ agent_maintenance = true, restart_hunt = intent })
        if quantity == 1 then
            next_bot:wait(function() return next_bot:read("agent-routes.request") end)
        else
            next_bot:allow("skill")
            next_bot:expect("skill")
            assert(not next_bot:read("agent-routes.request"))
        end
        assert(not next_bot:read("agent-operation.request"))
    end
end
