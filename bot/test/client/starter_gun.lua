-- 真实主控在首次登录、买枪交接和再次入图时都只按实装与当下权限决策。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local map, morgan, curry, selvin = 120000200, 1091000, 1091002, 1001000
local function weapon(slot, gun)
    local tag = gun and "b" or "a"
    local fp = tag:rep(32)
    local e = {
        ordinary = true,
        instance_fingerprint = fp,
        object_ref = ("eq1|mock-client|run|42|1|1|%d|%s|%s"):format(slot, fp, tag),
        body_slots = { -11 },
        requirements_known = true,
        requirements = {
            job = gun and 16 or 0,
            level = gun and 10 or 0,
            strength = 0,
            dexterity = 0,
            intelligence = 0,
            luck = 0,
            pop = 0,
        },
        expiration = "150842304000000000",
        remaining_upgrade_slots = 7,
        upgrade_count = 0,
        attack_speed = 5,
        action_set = gun and 9 or 1,
        after_image = gun and "gun" or "mace",
        strength = 0,
        dexterity = 0,
        intelligence = 0,
        luck = 0,
        max_hp = 0,
        max_mp = 0,
        weapon_attack = gun and 13 or 19,
        magic_attack = 0,
        weapon_defense = 0,
        magic_defense = 0,
        accuracy = 0,
        avoidability = 0,
        hands = 0,
        speed = 0,
        jump = 0,
    }
    return { inventory_type = 1, slot = slot, quantity = 1, item_id = gun and 1492000 or 1322005, equipment = e }
end

local function fixture(mode)
    local c = Client.new()
    c:manage("hunt", "restock", "equip", "buy_equipment")
    if mode == "no_buy" then c:manage("hunt", "restock", "equip") end
    if mode == "no_equip" then c:manage("hunt", "restock", "buy_equipment") end
    c:write(
        "management.state",
        c:read("management.state") .. "target_job=" .. (mode == "brawler" and 512 or 522) .. "\n"
    )
    c.world.map_id, c.world.facing, c.attack_terrain = map, "Right", true
    local ch = c.character
    ch.job, ch.level, ch.str, ch.dex, ch.int, ch.luk = 500, 10, 53, 9, 4, 4
    ch.mesos, ch.mesos_checksum_valid = mode == "poor" and 2999 or 10000, true
    ch.attack_profile = { family = "mace", weapon_id = 1322005, action_set = 1, move_action = 4 }
    ch.skills = { ["5001003"] = { level = 1, resource = { mpCon = 4, range = 215, bulletCount = 2, damage = 61 } } }
    ch.movement, ch.on_rope = { max_speed = 125, max_jump_height = 77 }, false
    c.inventory.capacities = { ["1"] = 24, ["2"] = 24 }
    c.inventory.equipped = { weapon(-11, false) }
    c.inventory.items = {
        { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 400 },
        { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 400 },
    }
    c.scene.npcs = {
        { template_id = morgan, object_id = 55, x = 10, y = 100 },
        { template_id = curry, object_id = 56, x = 20, y = 100 },
    }
    c:write("agent-supply.tsv", table.concat({
        "3\t2120000\t3\t2",
        "2000002\t100\t0\t300\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "2330000\t800\t10\t0\t0\t0\t0\t1",
        "120000200\t1091000\t1091000\t0\t1\t1492000",
        "120000200\t1091002\t1091002\t3\t2000002\t2000003\t2330000\t2",
        "starter_weapon\t10000\t1000000\t3000\t0\t0\t1",
        "1492000\t0\t-11\t7\t5\t10\t16"
            .. ("\t0"):rep(11)
            .. "\t13"
            .. ("\t0"):rep(8)
            .. "\t150842304000000000\t9\tgun",
    }, "\n") .. "\n")
    return c
end

local function route(c, previous)
    local header = c:wait(function()
        local now = c:read("agent-routes.request")
        return now ~= previous and now
    end)
    c:write("agent-routes.result", header .. "G\t" .. c.world.map_id .. "\nend\n")
    return header
end

local function operation(c, kind, npc)
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local session = c:session(c.id)
    local request = session.return_value
    assert(
        session.control_released and request.operation.kind == kind and request.operation.npc_id == npc,
        request.operation.kind
    )
    assert(request.resume.auto and not request.resume.previous)
    request.previous_session = c.id
    return request
end

local function resume(c, request, result)
    result.ok, result.map_id, result.scene_generation = true, c.world.map_id, 1
    request.result = result
    c:write("agent-operation.request", "")
    c:start({ agent_maintenance = true, agent_resume = request, handoff_from = c.id })
end

local function open(c, npc, price, medicine)
    local request = operation(c, "shop_open", npc)
    local ref = "0x500:0xaa:0x0"
    local rows = {
        {
            index = 0,
            item_id = medicine or (npc == selvin and 1332007 or npc == morgan and 1492000 or 2330000),
            unit_price = price,
            raw_price = price,
            bundle_quantity = 1,
            body_slots = npc ~= curry and { -11 } or nil,
        },
    }
    c.shop = {
        status = "ok",
        open = true,
        npc_id = npc,
        busy = false,
        buy_tab_index = 0,
        window = { instance_ref = ref },
        unavailable = {},
        buy_items = rows,
    }
    local shop = { npc_id = npc, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = rows }
    if npc == curry then shop.groups = { { item_id = 2330000, capacity = 800, cost = 600 } } end
    resume(c, request, { shop = shop })
    return shop
end

local function close(c, npc)
    local request = operation(c, "shop_close", npc)
    c.shop.open = false
    resume(c, request, {})
end

for _, mode in ipairs({ "no_buy", "no_equip", "poor", "brawler" }) do
    local c = fixture(mode)
    c:start({ agent_maintenance = true, agent_login = true })
    c:advance(2300)
    assert(not c:read("agent-routes.request") and not c:read("agent-operation.request"), mode)
    if mode == "no_buy" then
        -- 换装模块自己能提出需求，不因此获得购买权限。
        assert(c:read("state.json"):find('"equipment_need":1492000'))
        local _, checks = c:read("events.jsonl"):gsub('"status":"login_checked"', "")
        assert(checks == 1)
    end
end

do
    local c = fixture()
    c:start(true)
    local header = route(c)
    open(c, morgan, 3001)
    close(c, morgan)
    c:advance(2800)
    assert(c:read("agent-routes.request") == header and not c:read("agent-trade.receipt.lua"))
end

-- 购装授权不包括跨图；包里有可穿的枪时，没钱也能走免费门户去安全店图。
for _, owned in ipairs({ false, true }) do
    local c = fixture()
    c.world.map_id = 103000000
    c.terrain.monster_spawns = { { x = 20, y = 100 } }
    if owned then
        c:manage("equip", "travel")
        c:write("management.state", c:read("management.state") .. "target_job=522\n")
        c.character.mesos, c.inventory.items[3] = 0, weapon(1, true)
    end
    c:start(true)
    local header = owned and c:wait(function() return c:read("agent-routes.request") end)
    c:advance(2300)
    assert(not c:read("agent-operation.request"))
    -- 查路跨过两次盘点也不能取消或重开整备行程。
    assert(c:read("agent-routes.request") == (header or nil), c:read("state.json"))
    if owned then assert(c:read("state.json"):find('"supply":"planning"'), c:read("state.json")) end
end

for _, mode in ipairs({ "owned", "missing", "medicine", "busy", "gate_closed", "bag_gap", "shop_busy", "wallet_gap" }) do
    local c = fixture()
    c:allow("equip")
    local gun = weapon(1, true)
    if mode == "owned" then c.inventory.items[3] = gun end
    if mode == "medicine" then
        c:allow("shop_trade")
        c.inventory.items[1].quantity = 10
        c.character.mesos = 134800
    end
    c:start({ agent_maintenance = true, agent_login = true })
    local header
    if mode == "medicine" then
        header = route(c)
        open(c, curry, 320, 2000002)
        local stock = c.inventory.items[1]
        for i = 1, 4 do
            local buy = c:expect("shop_trade", i)
            assert(buy.item_id == 2000002 and buy.count > 0 and stock.quantity + buy.count <= 400, buy.count)
            c:feedback(buy, { dispatched = true, shop_quote = 320, session_id = c.id })
            stock.quantity, c.character.mesos = stock.quantity + buy.count, c.character.mesos - buy.count * 320
            if stock.quantity == 400 then break end
        end
        assert(c.character.mesos == 10000)
        close(c, curry)
    end
    if mode ~= "owned" then
        header = route(c, header)
        local shop = open(c, morgan, 3000)
        if mode == "wallet_gap" then
            -- 只为买枪进店，没有普通补货单，也不能按金币为零直接关店。
            c.character.mesos_checksum_valid = false
            c:advance(100)
            assert(c:read("agent-operation.request") == "" and not c:read("agent-trade.receipt.lua"))
            c.character.mesos_checksum_valid = true
        end
        local request = operation(c, "shop_buy_equipment", morgan)
        assert(request.operation.current_fingerprint == ("a"):rep(32) and request.operation.unit_price == 3000)
        c.character.mesos, c.inventory.items[3] = 7000, gun
        resume(c, request, {
            shop = shop,
            status = "bought",
            slot = 1,
            fingerprint = gun.equipment.instance_fingerprint,
            object_ref = gun.equipment.object_ref,
        })
        if mode == "bag_gap" or mode == "shop_busy" then
            local pending = assert(c:read("agent-trade.receipt.lua"))
            c.inventory.checksums_valid, c.shop.busy = mode ~= "bag_gap", mode == "shop_busy"
            c:advance(100)
            assert(c:read("agent-trade.receipt.lua") == pending and c:read("agent-operation.request") == "")
            assert(c:count("equip") == 0)
            c.inventory.checksums_valid, c.shop.busy = true, false
            if mode == "shop_busy" then c:tick(3000) end -- 恢复首拍先核实原单，不再补买。
        end
        close(c, morgan)
    end
    -- 购装已成交。换装门禁暂时不放行，不能把已核对的扣款锁成未知交易。
    if mode == "busy" or mode == "gate_closed" then
        if mode == "gate_closed" then c:reject(c:expect("equip"), "equip_native_gate_closed") end
        c.character.drop_gate_open = false
        c:advance(5500)
        assert(not c:read("agent-trade.receipt.lua") and not c:read("equipment.receipt.lua"), c:read("state.json"))
        assert(c:read("agent-routes.request") == header and c.character.mesos == 7000)
        c.character.drop_gate_open = true
    end
    local attempts = mode == "gate_closed" and 2 or 1
    local op = c:expect("equip", attempts)
    assert(op.destination == -11 and op.ref == gun.equipment.object_ref)
    c:dispatch(op)
    c.inventory.equipped[1], c.inventory.items[3] = weapon(-11, true), weapon(1, false)
    c.character.attack_profile = { family = "gun", weapon_id = 1492000, action_set = 9, move_action = 4 }
    header = route(c, header)
    assert(not c:read("equipment-proofs.log") and not c:read("agent-trade.receipt.lua"))
    local shop = open(c, curry, 600)
    for i = 1, 8 do
        local buy = operation(c, "shop_buy_group", curry)
        assert(buy.operation.item_id == 2330000 and buy.operation.capacity == 800 and buy.operation.cost == 600)
        c.inventory.items[3 + i] = { inventory_type = 2, slot = 2 + i, item_id = 2330000, quantity = 800 }
        c.character.mesos = c.character.mesos - 600
        resume(c, buy, { shop = shop })
    end
    close(c, curry)
    c:advance(2400)
    assert(c:read("agent-routes.request") == header and c:count("equip") == attempts)
    assert(c:read("state.json"):find('"loadout":"ready"') and not c:read("targets.json"):find('"hunt":'))
    c.scene.monsters = {
        {
            object_id = 8,
            template_id = 100100,
            x = 88,
            y = 100,
            active = true,
            can_fly = false,
            attack_rect = { left = 78, right = 98, top = 70, bottom = 100 },
        },
    }
    c:allow("skill", "move")
    c:command("hunt")
    assert(c:expect("skill").skill_id == 5001003)
end

-- 盘点与窗口轮流缺样不能重新计时，迟到的正确库存也不能解锁未决购买。
do
    local c = fixture()
    c:start({ agent_maintenance = true, agent_login = true })
    route(c)
    local shop = open(c, morgan, 3000)
    local request = operation(c, "shop_buy_equipment", morgan)
    local pending = assert(c:read("agent-trade.receipt.lua"))
    local gun = weapon(1, true)
    c.character.mesos, c.inventory.items[3], c.inventory.checksums_valid = 7000, gun, false
    resume(c, request, {
        shop = shop,
        status = "bought",
        slot = 1,
        fingerprint = gun.equipment.instance_fingerprint,
        object_ref = gun.equipment.object_ref,
    })
    c:advance(1200)
    c.inventory.checksums_valid, c.shop.busy = true, true
    c:advance(900)
    c.shop.busy = false
    c:advance(200)
    assert(c:read("agent-trade.receipt.lua") == pending and c:read("agent-operation.request") == "")
    assert(c:read("state.json"):find("trade_unconfirmed"))
end

-- 只少一瓶白药，登录购刀后不应另找药店，也不重放旧的狩猎。
do
    local c = fixture()
    c:allow("equip")
    c:write("management.state", (c:read("management.state"):gsub("target_job=522", "target_job=422")))
    c.world.map_id = 104000003
    c.scene.npcs = { { template_id = selvin, object_id = 55, x = 10, y = 100 } }
    c.character.job, c.character.skills = 400, { ["4001002"] = { level = 1, resource = { mpCon = 5 } } }
    c.inventory.items[1].quantity = 399
    c:write("agent-supply.tsv", table.concat({
        "3\t2120000\t2\t2",
        "2000002\t100\t0\t300\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "104000003\t1001000\t1001000\t0\t1\t1332007",
        "120000200\t1091002\t1091002\t2\t2000002\t2000003\t2",
        "starter_weapon\t10000\t1000000\t1000\t0\t0\t1",
        "1332007\t0\t-11\t7\t3\t8\t0"
            .. ("\t0"):rep(11)
            .. "\t22"
            .. ("\t0"):rep(8)
            .. "\t150842304000000000\t1\tswordOS",
    }, "\n") .. "\n")
    c:start({ agent_maintenance = true, agent_login = true })
    local header = c:wait(function() return c:read("agent-routes.request") end)
    c:write("agent-routes.result", header .. "G\t104000003\nG\t120000200\nend\n")
    local shop = open(c, selvin, 1000)
    local buy = operation(c, "shop_buy_equipment", selvin)
    assert(buy.operation.item_id == 1332007 and buy.operation.unit_price == 1000)
    local blade = weapon(1, true)
    blade.item_id, blade.equipment.requirements.job, blade.equipment.requirements.level = 1332007, 0, 8
    blade.equipment.attack_speed, blade.equipment.weapon_attack = 3, 22
    blade.equipment.action_set, blade.equipment.after_image = 1, "swordOS"
    c.character.mesos, c.inventory.items[3] = 9000, blade
    resume(c, buy, {
        shop = shop,
        status = "bought",
        slot = 1,
        fingerprint = blade.equipment.instance_fingerprint,
        object_ref = blade.equipment.object_ref,
    })
    close(c, selvin)
    c:dispatch(c:expect("equip"))
    blade.slot = -11
    blade.equipment.object_ref = weapon(-11, true).equipment.object_ref
    c.inventory.equipped[1], c.inventory.items[3] = blade, weapon(1, false)
    c.character.attack_profile = { family = "swordOS", weapon_id = 1332007, action_set = 1, move_action = 4 }
    c:advance(2400)
    assert(c:read("state.json"):find('"loadout":"ready"') and c:read("agent-routes.request") == header)
    assert(c:read("events.jsonl"):find("equipment_confirmed") and not c:read("targets.json"):find('"hunt":'))
end

-- 飞侠只有诅咒术，海盗已学双弹但还没换枪，自动战斗和狩猎都能用普攻。
for _, job in ipairs({ 400, 500 }) do
    local c = fixture()
    c:manage("hunt")
    c.character.job = job
    if job == 400 then c.character.skills = { ["4001002"] = { level = 1, resource = { mpCon = 5, x = -1 } } } end
    c.scene.monsters = {
        {
            object_id = 8,
            template_id = 100100,
            x = 60,
            y = 100,
            active = true,
            can_fly = false,
            attack_rect = { left = 48, right = 72, top = 70, bottom = 100 },
        },
    }
    c:allow("attack")
    c:start(true)
    c:advance(500)
    assert(c:read("targets.json"):find('"auto_skill_id":0') and not c:read("targets.json"):find('"hunt_unavailable"'))
    if job == 400 then
        c:command("combat", { mode = "objects", object_ids = "8" })
    else
        c:command("hunt")
    end
    local attack = c:expect("attack")
    c:command("stop")
    assert(c:expect("release").token == attack.token)
end
