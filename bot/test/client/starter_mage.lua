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

local function operation(c, kind, npc)
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local request = c:session(c.id).return_value
    assert(request.operation.kind == kind and request.operation.npc_id == (npc or flora), request.operation.kind)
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

local function enter_shop(c, price, quote, policy)
    local header = c:wait(function() return c:read("agent-routes.request") end)
    local extra = header:find("101000002") and "G\t101000002\n" or ""
    c:write("agent-routes.result", header .. "G\t101000001\n" .. extra .. "end\n")
    local open = operation(c, "shop_open")
    local ref = "0x500:0xaa:0x0"
    local rows = {}
    for _, item in ipairs({
        { 1322002, 10000 },
        { 1382002, 20000 },
        { 1382004, 10000 },
        { 1382005, 6000 },
        { 1382003, 6000 },
        { 1382000, 3000 },
        { 1372003, 38000 },
        { 1372004, 18000 },
        { 1372002, 9000 },
        { 1372006, 5000 },
        { wand, price },
    }) do
        rows[#rows + 1] = {
            index = #rows,
            item_id = item[1],
            unit_price = item[2],
            raw_price = item[2],
            bundle_quantity = 1,
            body_slots = { -11 },
        }
    end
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
    local shop =
        { npc_id = flora, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = quote or rows }
    if policy then
        c:write(
            "agent-supply.tsv",
            (c:read("agent-supply.tsv"):gsub("starter_weapon\t10000\t1000000\t3000\t0", policy))
        )
    end
    resume(c, open, { shop = shop })
    return header, shop
end

-- 野外有现成武器时，钱包缺样不应挡住前往安全点的整备。
do
    local c = fixture(232, "no_buy")
    c.world.map_id = 103000000
    c.character.mesos_checksum_valid = false
    c.inventory.items[3] = weapon(1, wand)
    c.scene.monsters = {
        {
            object_id = 8,
            template_id = 100100,
            x = 10,
            y = 100,
            active = true,
            can_fly = false,
            attack_rect = { left = 0, right = 20, top = 70, bottom = 100 },
        },
    }
    c:start(true)
    c:advance(1200)
    assert(c:read("agent-routes.request"), c:read("state.json"))
    assert(not c:read("agent-operation.request") and c:count("equip") == 0)
end

-- 已到店时，最高限价不是最低余额。仍要遵守重新加载的授权上限和保留额。
for _, case in ipairs({
    { limit = 1800, reserve = 100 },
    { limit = 1799, reserve = 100, issue = "weapon_price_limit" },
    { limit = 1800, reserve = 101, issue = "weapon_budget" },
}) do
    local c = fixture(232)
    c:start(true)
    enter_shop(c, 1800, nil, ("ok\t42\t100000\t%d\t%d"):format(case.limit, case.reserve))
    c.character.mesos = 1900
    if case.issue then
        local close = operation(c, "shop_close")
        assert(close.resume.weapon_issue == case.issue and not c:read("agent-trade.receipt.lua"))
    else
        local buy = operation(c, "shop_buy_equipment")
        assert(
            buy.operation.item_id == wand and buy.operation.unit_price == 1800 and buy.operation.mesos_reserve == 100
        )
    end
end

-- 有出战宠物和指导书，奖励药与普通药合计均已过安全线。武器店不卖药也不影响本轮的购装。
for _, food in ipairs({ 199, 200 }) do
    local c = fixture(232)
    c:manage(
        "equip",
        "buy_equipment",
        "travel",
        "restock",
        "manuals",
        "pet",
        "potions",
        "hunt",
        "sell_items",
        "sell_equipment",
        "return_trip",
        "paid_travel",
        "rewards",
        "cash",
        "pet_buy",
        "expand"
    )
    c:write("management.state", c:read("management.state") .. "target_job=232\n")
    c.ui = { status = "ok", windows = {} }
    c.character.level, c.character.mesos = 16, 6160000
    c.character.hp, c.character.max_hp, c.character.mp, c.character.max_mp = 240, 240, 500, 500
    c.character.pet_care = {
        character_id = c.character.id,
        generation = 6,
        active_count = 1,
        inventory_complete = true,
        pets = { { item_id = 5000041, instance = "4", slot = 1, active = true, fullness = 100 } },
        equipment = { ["23"] = 1812000 },
        hp_item = 0,
        mp_item = 0,
    }
    c.inventory.capacities = { ["1"] = 28, ["2"] = 40, ["3"] = 24, ["4"] = 24, ["5"] = 24 }
    local items = {}
    local function add(id, n) items[#items + 1] = { inventory_type = 2, slot = #items + 1, item_id = id, quantity = n } end
    for _ = 1, 4 do
        add(2010000, 100)
        add(2010003, 100)
    end
    add(2120000, food)
    add(2000016, food == 199 and 45 or 75)
    add(2000000, 97)
    add(2010001, 41)
    add(2000003, 84)
    if food == 200 then add(2000018, 30) end
    add(2050004, 9)
    add(2430033, 23)
    add(2000006, 79)
    add(2000006, 83)
    items[#items + 1] = { inventory_type = 5, slot = 1, item_id = 5000041 }
    c.inventory.items = items
    c:write(
        "agent-supply.tsv",
        table.concat({
            "3\t2120000\t10\t2",
            "2000000\t100\t0\t50\t0\t0\t0",
            "2000002\t100\t0\t300\t0\t0\t0",
            "2000003\t100\t0\t0\t100\t0\t0",
            "2000006\t100\t0\t0\t300\t0\t0",
            "2000016\t100\t0\t300\t0\t0\t0",
            "2000018\t100\t0\t0\t300\t0\t0",
            "2010000\t100\t0\t30\t0\t0\t0",
            "2010001\t100\t0\t100\t0\t0\t0",
            "2010003\t100\t0\t0\t50\t0\t0",
            "2120000\t200\t0\t0\t0\t0\t0",
            "101000001\t1031000\t1031000\t0\t23\t1372005",
            "101000002\t1031100\t1031100\t7\t2000000\t2000002\t2000003\t2000006\t2010000\t2010001\t2010003\t23",
            c:read("agent-supply.tsv"):match("starter_weapon.*"),
        }, "\n")
    )
    -- 一分钟狩猎消耗，续启后按实际剂量还原两小时 107/135 的红蓝药目标。
    local data = string.pack("<c3I4i2BI4I4I4I4dd", "HU1", c.character.id, -1, 1, 60000, 0, 0, 0, 107 / 120, 135 / 120)
    local sum = 0
    for i = 1, #data do
        sum = sum + i * data:byte(i)
    end
    c:write("hunt-usage-42.dat", data .. string.pack("<I4", sum))
    c:start(true)
    -- 保管箱无缺件且点券不足，不能妨碍本轮前往武器店。
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local fill = c:session(c.id).return_value
    assert(fill.operation.kind == "pet_fill" and fill.operation.buy == 1)
    fill.previous_session = c.id
    c.character.pet_care.generation = 8
    resume(c, fill, {
        status = "partial",
        character_id = c.character.id,
        pet_id = 5000041,
        instance = 4,
        withdrawn = 0,
        purchased = 0,
        spent = 0,
        cause = "insufficient_credit",
    })
    enter_shop(c, 2000)
    local buy = operation(c, "shop_buy_equipment")
    assert(buy.operation.item_id == wand and buy.resume.weapon_only)
    local report = c:read("state.json")
    assert(report:find('"hp_target":107') and report:find('"mp_target":135'), report)
    assert(
        report:find('"hp_have":' .. (food == 199 and 86 or 116))
            and report:find('"mp_have":' .. (food == 199 and 162 or 192)),
        report
    )
end

-- 不能因开店回执有合法报价就忽略本拍的超价、缺货和同号歧义。
for _, issue in ipairs({
    "weapon_price_limit",
    "weapon_quote_missing",
    "weapon_quote_ambiguous",
    "weapon_slot_mismatch",
    "unsupported_bundle",
    "weapon_unsafe_stock",
    "weapon_budget",
}) do
    local c = fixture(232)
    c:start(true)
    local price = issue == "weapon_price_limit" and 2001 or 2000
    enter_shop(c, price, { { item_id = wand, unit_price = 2000, bundle_quantity = 1, body_slots = { -11 } } })
    local rows = c.shop.buy_items
    if issue == "weapon_quote_missing" then
        rows[#rows] = nil
    elseif issue == "weapon_quote_ambiguous" then
        rows[#rows + 1] = {
            index = #rows,
            item_id = wand,
            unit_price = 2000,
            raw_price = 2000,
            bundle_quantity = 1,
            body_slots = { -11 },
        }
    elseif issue == "weapon_slot_mismatch" then
        rows[#rows].body_slots = {}
    elseif issue == "unsupported_bundle" then
        rows[#rows].bundle_quantity = 2
    elseif issue == "weapon_unsafe_stock" then
        c.inventory.items[1].quantity = 1
    elseif issue == "weapon_budget" then
        c.character.mesos = 1999
    end
    local close = operation(c, "shop_close")
    assert(close.resume.weapon_issue == issue and not close.resume.purchase_attempted, close.resume.weapon_issue)
    assert(not c:read("agent-trade.receipt.lua"))
end

-- 开窗回执只采到空货单，续启时同窗同页的实际报价已经齐全。
do
    local c = fixture(232)
    c:start(true)
    enter_shop(c, 2000, {})
    assert(operation(c, "shop_buy_equipment").operation.item_id == wand)
end

-- 手动补给先到武器店，超价后再到同图的模拟药店补一瓶，不能覆盖上一家店的拒单原因。
do
    local c = fixture(232)
    local npc = 1031100
    c.scene.npcs[2] = { template_id = npc, object_id = 56, x = 20, y = 100 }
    c.inventory.items[1].quantity = 399
    c:write("agent-supply.tsv", (c:read("agent-supply.tsv"):gsub("101000002", "101000001")))
    c:allow("shop_trade")
    c:start(true)
    c:command("supply")
    local header = enter_shop(c, 2001)
    local close = operation(c, "shop_close")
    assert(close.resume.weapon_issue == "weapon_price_limit")
    c.shop.open = false
    resume(c, close, {})
    local second = c:wait(function()
        local request = c:read("agent-routes.request")
        return request ~= header and request
    end)
    c:write("agent-routes.result", second .. "G\t101000001\nend\n")
    local open = operation(c, "shop_open", npc)
    local rows = { { index = 0, item_id = 2000002, unit_price = 320, raw_price = 320, bundle_quantity = 1 } }
    local ref = "0x600:0xbb:0x0"
    c.shop.npc_id, c.shop.open, c.shop.window.instance_ref, c.shop.buy_items = npc, true, ref, rows
    local shop = { npc_id = npc, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = rows }
    resume(c, open, { shop = shop })
    local buy = c:expect("shop_trade")
    assert(buy.item_id == 2000002 and buy.count == 1)
    c:feedback(buy, { dispatched = true, shop_quote = 320, session_id = c.id })
    c.inventory.items[1].quantity, c.character.mesos = 400, c.character.mesos - 320
    local last = operation(c, "shop_close", npc)
    assert(
        last.resume.weapon_target == wand and last.resume.weapon_issue == "weapon_price_limit",
        last.resume.weapon_issue
    )
    c.shop.open = false
    resume(c, last, {})
    c:advance(1200)
    local report = c:read("state.json")
    assert(report:find('"supply":"partial_safe"') and report:find('"weapon_issue":"weapon_price_limit"'), report)
end

for _, price in ipairs({ 2001, 2000 }) do
    local c = fixture(232)
    c.character.job, c.character.level = 0, 7
    c:allow("equip")
    c:start({ agent_maintenance = true, agent_login = true })
    c:advance(2400)
    assert(not c:read("agent-routes.request"))
    c.character.job, c.character.level = 200, 8
    local header, shop = enter_shop(c, price)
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
