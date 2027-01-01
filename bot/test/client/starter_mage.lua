-- 初心者的目录会同时列出其他职业的商品，转职和关店后仍要按当下实物判断。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local map, flora, wand = 101000001, 1031000, 1372005

local function weapon(slot, id)
    local club = id == 1322005
    local fp = ("%032x"):format(id)
    local e = {
        ordinary = true,
        body_slots = { -11 },
        requirements_known = true,
        instance_fingerprint = fp,
        object_ref = ("eq1|mock-client|run|42|1|1|%d|%s|%x"):format(slot, fp, id),
        requirements = {
            job = 0,
            level = club and 0 or 8,
            strength = 0,
            dexterity = 0,
            intelligence = 0,
            luck = 0,
            pop = 0,
        },
        expiration = "150842304000000000",
        remaining_upgrade_slots = 7,
        upgrade_count = 0,
        attack_speed = club and 5 or 6,
        action_set = club and 1 or 6,
        after_image = "mace",
        strength = 0,
        dexterity = 0,
        intelligence = 0,
        luck = 0,
        max_hp = 0,
        max_mp = 0,
        weapon_attack = club and 19 or 15,
        magic_attack = club and 0 or 23,
        weapon_defense = 0,
        magic_defense = 0,
        accuracy = 0,
        avoidability = 0,
        hands = 0,
        speed = 0,
        jump = 0,
    }
    return { inventory_type = 1, slot = slot, quantity = 1, item_id = id, equipment = e }
end

local function fixture(target, mode)
    local c = Client.new()
    c:manage("equip", "buy_equipment", "travel", "restock")
    if mode == "no_buy" then c:manage("equip", "travel", "restock") end
    if mode == "no_equip" then c:manage("buy_equipment", "travel", "restock") end
    c:write("management.state", c:read("management.state") .. "target_job=" .. target .. "\n")
    c.world.map_id = map
    c.scene.npcs = { { template_id = flora, object_id = 55, x = 10, y = 100 } }
    local ch = c.character
    ch.job, ch.level, ch.str, ch.dex, ch.int, ch.luk = 200, 8, 4, 4, 35, 10
    ch.mesos, ch.mesos_checksum_valid = mode == "poor" and 1999 or 5000, true
    ch.attack_profile = { family = "mace", weapon_id = 1322005, action_set = 1, move_action = 4 }
    c.inventory.capacities = { ["1"] = 24, ["2"] = 24 }
    c.inventory.equipped = { weapon(-11, 1322005) }
    c.inventory.items = {
        { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 400 },
        { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 400 },
    }
    local action = mode == "old_catalog" and "" or "\t6\tmace"
    c:write("agent-supply.tsv", table.concat({
        "3\t2120000\t2\t2",
        "2000002\t100\t0\t300\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "101000001\t1031000\t1031000\t0\t1\t1372005",
        "101000002\t1031100\t1031100\t2\t2000002\t2000003\t2",
        "starter_weapon\t10000\t1000000\t3000\t0\t0\t1",
        "1372005\t0\t-11\t7\t6\t8\t0"
            .. ("\t0"):rep(11)
            .. "\t15\t23"
            .. ("\t0"):rep(7)
            .. "\t150842304000000000"
            .. action,
    }, "\n") .. "\n")
    return c
end

local function operation(c, kind)
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local request = c:session(c.id).return_value
    assert(request.operation.kind == kind and request.operation.npc_id == flora, request.operation.kind)
    request.previous_session = c.id
    return request
end

local function resume(c, request, result)
    result.ok, result.map_id, result.scene_generation = true, map, 1
    request.result = result
    c:write("agent-operation.request", "")
    c:start({ agent_maintenance = true, agent_resume = request, handoff_from = c.id })
end

for _, mode in ipairs({ "no_buy", "no_equip", "poor", "old_catalog", "old_client", "unknown_staff", "other_route" }) do
    local c = fixture(232, mode)
    if mode == "unknown_staff" then
        c.inventory.items[3] = weapon(1, 1382000)
        c.inventory.items[3].equipment.after_image = nil
    elseif mode == "old_client" then
        c.inventory.equipped[1].equipment.action_set, c.inventory.equipped[1].equipment.after_image = nil, nil
    elseif mode == "other_route" then
        c.character.job = 210
    end
    c:start(true)
    c:advance(2400)
    assert(not c:read("agent-routes.request") and not c:read("agent-operation.request") and c:count("equip") == 0, mode)
end

for _, target in ipairs({ 212, 222, 232 }) do
    local c = fixture(target, target == 212 and "no_buy" or nil)
    local staff = weapon(1, 1382000)
    staff.equipment.requirements =
        { job = 2, level = 10, strength = 0, dexterity = 0, intelligence = 32, luck = 13, pop = 0 }
    staff.equipment.attack_speed, staff.equipment.magic_attack = 8, 25
    c.character.level, c.character.luk, c.inventory.items[3] = 10, 13, staff
    c:allow("equip")
    c:start(true)
    assert(c:expect("equip").ref == staff.equipment.object_ref)
    assert(not c:read("agent-routes.request"))
end

for _, price in ipairs({ 2001, 2000 }) do
    local c = fixture(232)
    c.character.job, c.character.level = 0, 7
    c:allow("equip")
    c:start({ agent_maintenance = true, agent_login = true })
    c:advance(2400)
    assert(not c:read("agent-routes.request"))
    c.character.job, c.character.level = 200, 8
    local header = c:wait(function() return c:read("agent-routes.request") end)
    c:write("agent-routes.result", header .. "G\t101000001\nG\t101000002\nend\n")
    local open = operation(c, "shop_open")
    local ref = "0x500:0xaa:0x0"
    local rows = {
        { index = 0, item_id = wand, unit_price = price, raw_price = price, bundle_quantity = 1, body_slots = { -11 } },
    }
    c.shop = {
        status = "ok",
        open = true,
        npc_id = flora,
        busy = false,
        buy_tab_index = 0,
        window = { instance_ref = ref },
        unavailable = {},
        buy_items = rows,
    }
    local shop = { npc_id = flora, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = rows }
    resume(c, open, { shop = shop })
    if price == 2000 then
        local buy = operation(c, "shop_buy_equipment")
        assert(buy.operation.item_id == wand and buy.operation.unit_price == price)
        assert(buy.operation.current_fingerprint == c.inventory.equipped[1].equipment.instance_fingerprint)
        local acquired = weapon(1, wand)
        c.character.mesos, c.inventory.items[3] = 3000, acquired
        resume(c, buy, {
            shop = shop,
            status = "bought",
            slot = 1,
            fingerprint = acquired.equipment.instance_fingerprint,
            object_ref = acquired.equipment.object_ref,
        })
    end
    local close = operation(c, "shop_close")
    c.shop.open = false
    resume(c, close, {})
    if price == 2000 then
        local op = c:expect("equip")
        assert(op.destination == -11 and op.ref == c.inventory.items[3].equipment.object_ref)
        c:dispatch(op)
        c.inventory.equipped[1], c.inventory.items[3] = weapon(-11, wand), weapon(1, 1322005)
        c.character.attack_profile = { family = "mace", weapon_id = wand, action_set = 6, move_action = 4 }
    end
    c:advance(2400)
    assert(not c:read("agent-trade.receipt.lua") and not c:read("equipment-proofs.log"))
    assert(c:read("agent-routes.request") == header and c:read("agent-operation.request") == "")
    if price == 2000 then
        assert(c:count("equip") == 1 and c:read("events.jsonl"):find("equipment_confirmed"))
        assert(c:read("state.json"):find('"loadout":"ready"'))
    end
end
