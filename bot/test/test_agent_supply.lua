package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local supply = require("lib.supply.plan")
local restock = require("lib.supply.restock")

local hp, mp, food, scroll = 2000001, 2000003, 2120000, 2030000
local star, bullet = 2070000, 2330000
local function store(npc, cost, ids)
    return { map_id = 100, npc_id = npc, items = ids, reachable = true, cost = cost }
end

local function fixture(weapon)
    local shop = store(1, 3, { hp, mp, scroll, food, 2060000, 2061000 })
    local catalog = {
        food_id = food,
        items = {
            { item_id = hp, stack_max = 100, recovery = { hp = 150 } },
            { item_id = mp, stack_max = 100, recovery = { mpR = 50 } },
            { item_id = food, stack_max = 100 },
            { item_id = scroll, stack_max = 100 },
            { item_id = 2060000, stack_max = 1000 },
            { item_id = 2061000, stack_max = 500 },
            { item_id = star, base_stack_max = 500 },
            { item_id = bullet, stack_max = 600 },
        },
        shops = { shop },
    }
    local game = {
        character = {
            status = "ok", id = 101.0, level = 40, max_hp = 300, max_mp = 100, job = 410,
            skills_complete = true, skills = {}, mesos = 20000.0, mesos_checksum_valid = true,
        },
        world = { map_id = 100.0 },
        inventory = {
            status = "ok", checksums_valid = true, capacities = { ["2"] = 24.0 }, unavailable = {},
            equipped = weapon and { { slot = -11, item_id = weapon } } or {}, items = {},
        },
    }
    local slots = game.inventory.items
    local function add(id, quantity)
        local entry = { inventory_type = 2.0, slot = #slots + 1.0, item_id = id + 0.0, quantity = quantity }
        slots[#slots + 1] = entry
        return entry
    end
    add(scroll, 20)
    for _ = 1, 4 do add(hp, 100) end
    for _ = 1, 4 do add(mp, 100) end
    return game, catalog, add, shop, slots
end

local function live(shop, id, price)
    local item = { item_id = id, unit_price = price, bundle_quantity = 1 }
    return { npc_id = shop.npc_id, busy = false, buy_items = { item } }
end

-- 装不下两小时全量时，先分给每种物资一小时，不能第一张红药单就把所有余位占完。
do
    local game, data, add, shop, slots = fixture(1452000)
    local goal = {hp = 1200, mp = 1200, family = 2060, ammo = 4000}
    game.inventory.capacities["2"] = 16
    add(2060000, 1000)
    local window = live(shop, hp, 1)
    window.buy_items[2], window.buy_items[3] = live(shop, mp, 1).buy_items[1], live(shop, 2060000, 1).buy_items[1]
    local cycle = restock.new()
    local function plan() return supply.plan(game, data, false, shop, window, false, goal) end
    assert(restock.slots_needed(plan()) == 19)
    for _, spec in ipairs({{hp, 200}, {mp, 200}, {2060000, 1000}, {hp, 100}}) do
        local tx = restock.step(cycle, plan(), shop, window)
        assert(tx.item_id == spec[1] and tx.count == spec[2])
        local stack = tx.item_id == 2060000 and 1000 or 100
        for _ = 1, tx.count // stack do add(tx.item_id, stack) end
        game.character.mesos = game.character.mesos - tx.cost
        assert(restock.confirm(cycle, plan()))
    end
    assert(#slots == 16 and plan().free_slots == 0 and not plan().complete)
    assert(restock.step(cycle, plan(), shop, window).kind == "next_shop")
    -- 扩格后仍只补剩余需求；首批同号堆中空位不能重复扣格。
    game.inventory.capacities["2"] = 24
    slots[2].quantity = 65
    assert(restock.slots_needed(plan()) == 13)
    local tx = restock.step(restock.new(), plan(), shop, window)
    assert(tx.item_id == hp and tx.count == 535)
end

do
    local game, data, add, _, slots = fixture()
    local catalog = supply.compile(data)
    local p = supply.plan(game, catalog, false)
    assert(p.complete and p.safe_to_resume and not p.low and not p.roles.food and not p.roles.ammo)
    assert(p.hp_item == hp and p.mp_item == mp and p.mesos == 20000)
    slots[1].quantity = 11
    add(2030004, 99)
    local feed = add(food, 10)
    for i = 2, 5 do slots[i].quantity = 5 end
    p = supply.plan(game, catalog, true)
    assert(not p.low and not p.complete and p.safe_to_resume and #p.orders == 2)
    assert(p.items[hp].count == 380 and p.items[food].count == 190 and not p.items[scroll])
    slots[2].quantity = 4
    p = supply.plan(game, catalog, true)
    assert(p.low and not p.safe_to_resume and p.roles.hp.have == 19)
    slots[2].quantity, feed.quantity = 5, 150
    -- 即使商店仍在卖通用卷，存量也只供导航查询，不触发补给或影响安全量。
    for _, n in ipairs({10, 9, 0}) do
        slots[1].quantity = n
        p = supply.plan(game, catalog, true)
        assert(not p.low and p.safe_to_resume and p.counts[scroll] == n and p.items[food].count == 50)
        assert(not p.items[scroll] and not p.roles.scroll and not p.items[2030004])
    end
    slots[1].quantity, feed.quantity = 20, 9
    assert(supply.plan(game, catalog, true).low and not supply.plan(game, catalog, false).low)
    feed.quantity = nil
    p = supply.plan(game, catalog, true)
    assert(not p.low and not p.items[food] and p.unknown.food)
    game.inventory.unavailable = { "stale" }
    p = supply.plan(game, catalog, false)
    assert(p.error and not p.low and #p.orders == 0 and not p.safe_to_resume)
end

do
    local game, data, add, shop, slots = fixture()
    game.character.max_hp = 301
    data.items[#data.items + 1] = { item_id = 2000002, stack_max = 80, recovery = { hp = 300 } }
    data.items[#data.items + 1] = { item_id = 2000005, stack_max = 100, recovery = { hpR = 50, mpR = 50 } }
    shop.items = { hp, 2000002, 2000005, mp }
    local p = supply.plan(game, data, false)
    -- 升到 301 HP，150 点药不再是采购候选，但背包里的四组足够使用。
    assert(p.hp_item == hp and p.roles.hp.have == 400 and p.mp_item == mp and not p.low and p.complete)
    assert(not p.medicines.hp[hp] and p.medicines.hp[2000005])
    p = supply.plan(game, data, false, shop, nil, false, {hp=450, mp=100})
    assert(p.roles.hp.have == 400 and p.roles.hp.missing == 50 and not p.items[hp])
    assert(p.items[2000005].count == 50 and not p.low)
    for i = 2, 5 do slots[i].quantity = 0 end
    add(2000002, 1)
    p = supply.plan(game, data, false)
    assert(p.hp_item == 2000002 and p.items[2000002].count == 319)
    game.inventory.items = { game.inventory.items[1], game.inventory.items[10] }
    shop.items = { 2000005 }
    p = supply.plan(game, data, false)
    assert(p.hp_item == 2000002 and not p.mp_item and #p.orders == 1 and p.orders[1].count == 799)
    game.inventory.items[2].item_id = 2000005
    p = supply.plan(game, data, false)
    assert(p.hp_item == 2000005 and p.mp_item == 2000005 and p.orders[1].count == 799)
end

do
    local game, data, _, shop, slots = fixture()
    data.items[#data.items + 1] = { item_id = 2000002, stack_max = 100, recovery = { hp = 300 } }
    data.shops[2] = store(2, 3, { 2000002, mp })
    local catalog = supply.compile(data)
    shop.reachable = false
    slots[2].quantity = 80
    local p = supply.plan(game, catalog, false)
    assert(p.hp_item == hp and p.roles.hp.item_id == 2000002 and not p.low and p.safe_to_resume)
    for i = 2, 5 do slots[i].quantity = 0 end
    p = supply.plan(game, catalog, false)
    assert(not p.hp_item and p.roles.hp.item_id == 2000002 and p.low)
    data.shops[2].reachable = false
    p = supply.plan(game, catalog, false)
    assert(p.low and not restock.choose(restock.new(), p, catalog.shops))
end

-- 同效奖励药与普通药共用安全线和四组目标；原槽空间、成交前后数量仍按商品号核对。
do
    local game, data, add, shop, slots = fixture()
    game.character.max_hp, game.character.max_mp = 600, 600
    local white, water = 2000002, 2000006
    local free_hp, free_mp = 2000016, 2000018
    for _, id in ipairs({ white, water, free_hp, free_mp }) do
        local role = (id == white or id == free_hp) and "hp" or "mp"
        data.items[#data.items + 1] = { item_id = id, stack_max = 100, recovery = { [role] = 300 } }
    end
    shop.items = { white, water }
    for i = 2, 9 do slots[i] = nil end
    local red, reward = add(white, 9), add(free_hp, 10)
    for _ = 1, 3 do add(water, 100) end
    local blue = add(free_mp, 100)
    local window = live(shop, white, 10)
    window.buy_items[2] = { item_id = water, unit_price = 15, bundle_quantity = 1 }
    local cycle = restock.new()
    local p = supply.plan(game, data, false, shop, window)
    assert(p.low and not p.safe_to_resume and p.roles.hp.have == 19 and p.roles.hp.missing == 381)
    assert(p.roles.mp.missing == 0 and p.mp_item == free_mp and #p.orders == 1)
    local tx = restock.step(cycle, p, shop, window)
    assert(tx.item_id == white and tx.count == 1 and tx.quantity_before == 9)
    game.character.mesos = game.character.mesos - tx.cost
    reward.quantity = 11
    assert(not restock.confirm(cycle, supply.plan(game, data, false)))
    reward.quantity, red.quantity = 10, 10
    p = supply.plan(game, data, false, shop, window)
    assert(restock.confirm(cycle, p) and not p.low and p.safe_to_resume and p.items[white].count == 380)
    assert(p.hp_item == free_hp)
    game.inventory.capacities["2"] = #slots
    tx = restock.step(cycle, supply.plan(game, data, false, shop, window), shop, window)
    assert(tx.item_id == white and tx.count == 90, "不能把奖励药的半空槽当成普通药的容量")
    blue.quantity = nil
    p = supply.plan(game, data, false)
    assert(p.unknown.mp == "quantity_unavailable" and not p.safe_to_resume and not p.items[water])
end

-- 达到等级才合并，跨药号抵扣库存；宠物优先绑定奖励药。
do
    local game, data, add, shop, slots = fixture()
    local gift = { item_id = 2000016, stack_max = 100, recovery = { hp = 300 } }
    data.items[#data.items + 1] = gift
    slots[2].quantity = 0
    add(gift.item_id, 100)
    local p = supply.plan(game, data, false)
    assert(p.complete and p.roles.hp.have == 400 and p.counts[hp] == 300)
    gift.req_level = 41
    assert(supply.plan(game, data, false).items[hp].count == 100)
    gift.req_level = 40
    slots[3].quantity, slots[4].quantity, slots[5].quantity = 1, 0, 0
    p = supply.plan(game, data, false)
    assert(p.hp_item == gift.item_id and p.items[hp].count == 299)
    slots[3].quantity = 0
    local large = 2000007
    data.items[#data.items + 1] = { item_id = large, stack_max = 100, recovery = { hp = 1000 } }
    shop.items = { large, mp }
    p = supply.plan(game, data, false, shop, live(shop, large, 50))
    assert(p.items[large].count == 300 and p.hp_item == gift.item_id)
end

-- 双恢复药只能抵扣一次；宠物可以用小药不等于能拿小药替代大药。
do
    local game, data, add, shop, slots = fixture()
    local both = 2000004
    data.items[#data.items + 1] = { item_id = both, stack_max = 100, recovery = { hpR = 50, mpR = 50 } }
    data.items[#data.items + 1] = { item_id = 2000016, stack_max = 100, recovery = { hp = 300 } }
    data.items[#data.items + 1] = { item_id = 2000018, stack_max = 100, recovery = { mp = 300 } }
    shop.items = { both }
    for i = 2, 9 do slots[i] = nil end
    game.character.max_hp, game.character.max_mp = 600, 600
    add(2000016, 100)
    add(2000018, 50)
    local p = supply.plan(game, data, false)
    assert(p.hp_item == 2000016 and p.mp_item == 2000018 and not p.low and #p.orders == 1)
    assert(p.items[both].count == 650 and p.roles.hp.missing == 300 and p.roles.mp.missing == 350)
    game.character.max_hp = 601
    p = supply.plan(game, data, false)
    assert(not p.low and p.hp_item == 2000016 and p.mp_item == 2000018 and p.items[both].count == 650)
    game.character.max_hp = 751
    p = supply.plan(game, data, false)
    assert(p.low and p.hp_item == 2000016 and p.items[both].count == 750 and not p.manual_roles.hp)
    assert(p.roles.hp.backup == 99 and p.roles.hp.have == 0 and p.items[both].needed == 20)
    game.character.max_hp = 600
    for _ = 1, 6 do add(both, 100) end
    p = supply.plan(game, data, false)
    assert(p.items[both].count == 50 and p.roles.hp.missing == 0 and p.roles.mp.missing == 50)
    add(both, 50)
    p = supply.plan(game, data, false)
    assert(p.complete and #p.orders == 0 and not restock.choose(restock.new(), p, data.shops))
end

-- 有书的弓手带着够用的普通药去补箭，店内不能重排成几百个西瓜。
do
    local game, data, add, shop, slots = fixture(1452000)
    for i = 2, 9 do slots[i] = nil end
    game.character.max_hp, game.character.max_mp = 616, 372
    local gift = {item_id=2000016, stack_max=100, recovery={hp=300}}
    data.items = {gift, {item_id=2000018, stack_max=100, recovery={mp=300}},
        {item_id=2000002, stack_max=100, recovery={hp=300}}, {item_id=2000006, stack_max=100, recovery={mp=300}},
        {item_id=2001000, stack_max=100, recovery={hp=1000,mp=1000}},
        {item_id=2060000,stack_max=1000},{item_id=scroll,stack_max=100},{item_id=food,stack_max=100}}
    shop.items = {2001000, 2000006, 2060000}
    add(2430033,99); add(2430033,73); add(food,100); add(food,100)
    for _ = 1, 2 do add(2000002,100); add(2000006,100) end
    add(2000002,75); add(2000006,96)
    local function plan()
        return supply.plan(game,data,true,shop,nil,true)
    end
    local p = plan()
    assert(p.roles.hp.have == 275 and p.roles.mp.have == 296 and p.roles.hp.safe and p.roles.mp.safe)
    assert(#p.orders == 1 and p.orders[1].item_id == 2060000 and not p.medicines.hp[2000002])
    local red, blue = add(2000016,1), add(2000018,1)
    p = plan()
    assert(p.hp_item == 2000016 and p.mp_item == 2000018 and #p.orders == 1)
    red.quantity = 0
    p = plan()
    assert(p.hp_item == 2000002 and p.mp_item == 2000018)
    red.quantity, blue.quantity, gift.req_level = 1, 0, 41
    assert(plan().hp_item ~= 2000016 and plan().mp_item == 2000006)
    gift.req_level, game.character.max_hp = 40, 1100
    p = plan()
    assert(p.hp_item == 2000016 and not p.roles.hp.safe and p.items[2001000].count == 400)
    assert(p.roles.hp.backup == 276 * 300 // 440)
    red.quantity = 0
    assert(plan().hp_item == 2000002 and not plan().roles.hp.safe)
    red.quantity = 1
    add(2001000,50)
    assert(plan().hp_item == 2000016)
    red.quantity = 0
    assert(plan().hp_item == 2001000)
end

do
    local game, data, add = fixture(1452000)
    add(2060001, 299)
    local drop = add(2060002, 101)
    add(2061001, 400)
    add(2060003, 1000)
    data.items[#data.items + 1] = { item_id = 2060003, stack_max = 1000, req_level = 50 }
    local p = supply.plan(game, data, false)
    assert(p.items[2060000].count == 3600 and not p.items[2061000])
    drop.quantity = 3701
    assert(supply.plan(game, data, false).complete)
    game.inventory.equipped[1].item_id = 1462000
    p = supply.plan(game, data, false)
    assert(p.items[2061000].count == 1600 and not p.items[2060000])
    game.inventory.equipped = nil
    p = supply.plan(game, data, false)
    assert(p.unknown.ammo and not p.safe_to_resume and not p.complete)
end

do
    local game, data, add, shop = fixture(1472000)
    game.character.skills["4100000"] = { level = 5 }
    local groups = {}
    for i, n in ipairs({ 0, 0, 0, 35, 230, 550, 550, 550 }) do groups[i] = add(star, n) end
    add(bullet, 0)
    game.inventory.capacities["2"] = 18
    local p = supply.plan(game, data, false)
    assert(#p.orders == 5 and p.roles.ammo.groups == 8 and not p.low and p.roles.ammo.target == 4400)
    local cycle = restock.new()
    assert(not restock.choose(cycle, p, data.shops))
    shop.recharge = true
    assert(restock.choose(cycle, p, data.shops) == shop)
    local window = { npc_id = 1, busy = false, recharges = {} }
    for _, group in ipairs(groups) do
        window.recharges[#window.recharges + 1] = {
            item_id = star, slot = group.slot, quantity = group.quantity, capacity = 550, cost = 550 - group.quantity,
        }
    end
    for _ = 1, 5 do
        local tx = restock.step(cycle, p, shop, window)
        assert(tx.kind == "recharge" and tx.count == 550 - tx.quantity_before)
        assert(restock.step(cycle, p, shop, window).kind == "hold")
        game.character.mesos = game.character.mesos - tx.cost
        assert(not restock.confirm(cycle, supply.plan(game, data, false)))
        game.inventory.items[tx.slot].quantity = 550
        p = supply.plan(game, data, false)
        assert(restock.confirm(cycle, p))
    end
    assert(p.complete and p.roles.ammo.groups == 8 and #cycle.confirmed == 5)
    game.character.skills_complete, game.character.skills = false, {}
    p = supply.plan(game, data, false)
    assert(p.unknown.ammo and not p.safe_to_resume and not p.low and #p.orders == 0)
end

do
    local game, data, add, shop = fixture(1472061)
    data.items[#data.items + 1] = {item_id = 2070015, base_stack_max = 1000, recharge_priced = false}
    data.items[7].basic, shop.recharge = true, true
    shop.items[#shop.items + 1] = star
    add(2070015, 77)
    local p = supply.plan(game, data, false)
    assert(p.roles.ammo.groups == 1 and p.roles.ammo.unpriced == 1 and p.roles.ammo.have == 77)
    assert(#p.orders == 1 and p.orders[1].kind == "buy_group" and p.orders[1].count == 7)
    for _ = 1, 7 do add(star, 500) end
    p = supply.plan(game, data, false)
    assert(#p.orders == 0 and p.safe_to_resume and not p.complete and not p.low)
    assert(p.roles.ammo.groups == 8 and p.roles.ammo.have == 3577 and not restock.choose(restock.new(), p, data.shops))
    game.inventory.items[#game.inventory.items].quantity = 30
    p = supply.plan(game, data, false)
    assert(#p.orders == 1 and p.orders[1].kind == "recharge" and p.orders[1].item_id == star)
end

do
    local game, data, add, shop = fixture(1492000)
    local group = add(bullet, 30)
    add(2330002, 800) -- 仅等级 50 以上可用。
    local p = supply.plan(game, data, false)
    assert(not p.low and p.roles.ammo.missing_groups == 7 and #p.orders == 1 and p.unknown.missing_groups)
    group.quantity = 29
    shop.items[#shop.items + 1] = bullet
    data.items[8].basic = true
    p = supply.plan(game, data, false)
    assert(p.low and #p.orders == 2 and p.orders[2].count == 7)
    local cycle, window = restock.new(), live(shop, bullet, 50)
    assert(restock.step(cycle, p, shop, window).kind == "next_shop") -- 普通行不是购组证据。
    cycle = restock.new()
    window.groups = { { item_id = bullet, capacity = 600, cost = 50 } }
    local tx = restock.step(cycle, p, shop, window)
    assert(tx.kind == "buy_group" and tx.count == 1)
    group.quantity, game.character.mesos = 600, 19950
    assert(not restock.confirm(cycle, supply.plan(game, data, false))) -- 充旧组不证明新购。
    group.quantity = 29
    add(bullet, 600)
    assert(restock.confirm(cycle, supply.plan(game, data, false)) and cycle.new_groups == 6)
end

do
    local game, data, add, shop = fixture(1492000)
    for _ = 1, 8 do add(bullet, 0) end
    data.items[8].basic = true
    shop.items[#shop.items + 1] = bullet
    local cycle, p = restock.new(), supply.plan(game, data, false)
    assert(p.low and not p.safe_to_resume and p.roles.ammo.missing_groups == 0 and #p.orders == 8)
    assert(not restock.choose(cycle, p, data.shops))
    table.remove(game.inventory.items)
    p = supply.plan(game, data, false)
    assert(p.roles.ammo.missing_groups == 1 and not restock.choose(cycle, p, data.shops))
    assert(restock.choose(restock.new(), p, data.shops) == shop)
    game.inventory.items[10].quantity = nil
    p = supply.plan(game, data, false)
    assert(p.unknown.missing_groups and not restock.choose(restock.new(), p, data.shops))
end

do
    local game, data, add, shop, slots = fixture()
    local closer, far = store(2, 1, { food }), store(3, 4, { hp, food })
    local feed = add(food, 99)
    slots[2].quantity = 90
    local cycle, p = restock.new(), supply.plan(game, data, true)
    local shops = { closer, far, shop }
    assert(restock.choose(cycle, p, shops) == shop)
    restock.skip(cycle, shop, "unreachable")
    assert(restock.choose(cycle, p, shops) == far)
    far.reachable = false
    assert(restock.choose(cycle, p, shops) == closer)
    local cheaper = store(4, 1, {food})
    closer.fare, cheaper.fare = 5000, 500
    assert(restock.choose(cycle, p, {closer, cheaper}) == cheaper)
    game.inventory.capacities["2"] = 10
    local window = live(closer, food, 10)
    p = supply.plan(game, data, true)
    window.busy = true
    assert(restock.step(cycle, p, closer, window).kind == "wait")
    window.busy = false
    local tx = restock.step(cycle, p, closer, window)
    assert(tx.kind == "buy" and tx.count == 1 and tx.cost == 10) -- 满包只能填原槽。
    feed.quantity = 100
    assert(not restock.confirm(cycle, supply.plan(game, data, true)))
    game.character.mesos, game.character.id = 19990, 102
    assert(not restock.confirm(cycle, supply.plan(game, data, true)))
    assert(not restock.choose(cycle, p, shops))
    game.character.id = 101
    p = supply.plan(game, data, true)
    assert(restock.confirm(cycle, p))
    assert(restock.step(cycle, p, closer, window).kind == "next_shop")
    assert(not restock.choose(cycle, p, shops))
end

do
    local game, data, _, shop, slots = fixture()
    slots[2].quantity, game.character.mesos = 8, 15
    local cycle, window = restock.new(), live(shop, hp, 10)
    local p = supply.plan(game, data, true)
    local tx = restock.step(cycle, p, shop, window)
    assert(tx.count == 1 and tx.item_id == hp and tx.cost == 10)
    restock.reject(cycle, "declined")
    assert(restock.step(cycle, p, shop, window).kind == "next_shop")
    assert(not restock.choose(cycle, p, data.shops))
    game.character.mesos_checksum_valid = false
    assert(restock.step(restock.new(), supply.plan(game, data, false), shop, window).kind == "wait")
end

do
    local game, data, _, shop, slots = fixture(1452000)
    slots[2].quantity = 19
    for i = 3, 5 do slots[i].quantity = 0 end
    local cycle, window = restock.new(), live(shop, 2060000, 1)
    window.buy_items[2] = { item_id = hp, bundle_quantity = 1, unit_price = 20 }
    local p = supply.plan(game, data, false)
    local tx = restock.step(cycle, p, shop, window)
    assert(tx.item_id == hp and tx.count == 1) -- 先补足恢复药安全量，再补箭矢。
    slots[2].quantity, game.character.mesos = 20, 19980
    p = supply.plan(game, data, false)
    assert(restock.confirm(cycle, p))
    tx = restock.step(cycle, p, shop, window)
    assert(tx.item_id == 2060000 and tx.count == 200)
    restock.reject(cycle, "declined")
    window.buy_items[3] = window.buy_items[2]
    assert(restock.step(cycle, p, shop, window).kind == "next_shop")
    assert(cycle.reasons["buy:2000001:0"] == "ambiguous_quote")
    game.world.map_id = 101
    assert(restock.step(restock.new(), supply.plan(game, data, false), shop, window).kind == "wait")
end

-- 宠粮不参与一小时采购，不能挤掉下家店红药的最后一格。
do
    local game, data, _, _, slots = fixture()
    local pet_shop = store(3, 0, {food})
    data.shops[2] = pet_shop
    for i = 2, 5 do slots[i].quantity = 5 end
    game.inventory.capacities["2"] = #slots + 1
    local window = live(pet_shop, food, 10)
    local p = supply.plan(game, data, true, pet_shop, window, false, {hp=400, mp=400})
    assert(p.other_slots == 2 and p.free_slots == 1 and p.items[food].count == 200)
    assert(restock.step(restock.new(), p, pet_shop, window).kind == "next_shop")
end

-- 标准箭矢按四整组补差，计入现有兼容掉落，不把弩矢当作弓矢。逐笔用实收确认。
do
    local game, data, add, shop = fixture(1452002)
    data.items[5].stack_max = 2000
    local window = live(shop, 2060000, 1)
    add(2061000, 649)
    add(2060000, 2000)
    local partial = add(2060000, 1782)
    local catalog = supply.compile(data)
    local p = supply.plan(game, catalog, false)
    assert(p.roles.ammo.target == 8000 and p.roles.ammo.low == 400 and p.roles.ammo.have == 3782)
    assert(p.items[2060000].count == 4218)
    game.inventory.capacities["2"] = #game.inventory.items
    p = supply.plan(game, catalog, false)
    assert(restock.step(restock.new(), p, shop, window).count == 218 and p.roles.ammo.missing == 4218)
    game.character.mesos = 186
    p = supply.plan(game, catalog, false)
    assert(restock.step(restock.new(), p, shop, window).count == 186)
    game.character.mesos = 20000
    partial.quantity = 2000
    p = supply.plan(game, catalog, false)
    assert(not p.complete and p.safe_to_resume and restock.step(restock.new(), p, shop, window).kind == "next_shop")
    game.inventory.capacities["2"] = #game.inventory.items + 2
    for i = 1, 4 do
        local cycle = restock.new()
        p = supply.plan(game, catalog, false)
        local tx = restock.step(cycle, p, shop, window)
        assert(tx.item_id == 2060000 and tx.count == 1000 and tx.target == 8000)
        if i % 2 == 1 then partial = add(2060000, tx.count) else partial.quantity = partial.quantity + tx.count end
        game.character.mesos = game.character.mesos - tx.cost
        assert(restock.confirm(cycle, supply.plan(game, catalog, false)))
    end
    p = supply.plan(game, catalog, false)
    assert(p.free_slots == 0 and p.complete and p.roles.ammo.have == 8000 and #p.orders == 0)
end

do
    local game, data, add, shop = fixture(1462000)
    data.items[6].stack_max = 2000
    local arrows = add(2061001, 400)
    game.inventory.capacities["2"] = #game.inventory.items + 1
    local p = supply.plan(game, data, false)
    assert(not p.low and p.roles.ammo.target == 8000 and p.roles.ammo.have == 400)
    arrows.quantity = 399
    p = supply.plan(game, data, false)
    assert(p.low and not p.safe_to_resume and restock.step(restock.new(), p, shop, live(shop, 2061000, 1)).count == 1)
    game.inventory.capacities["2"] = #game.inventory.items
    p = supply.plan(game, data, false)
    assert(p.low and not p.safe_to_resume and not p.complete)
    assert(restock.step(restock.new(), p, shop, live(shop, 2061000, 1)).kind == "next_shop")
end

-- 射手村：特殊药品能兼作红蓝药；回城卷不算额外覆盖，只有缺宠粮时才为它去另一家店。
do
    local game, data, _, luna = fixture()
    local red, special = 2000000, 2000004
    local event = store(9000069, 0, { special })
    event.map_id = 100000000
    luna.map_id, luna.npc_id, luna.cost = 100000102, 1011100, 1
    luna.items = { red, hp, mp, food, scroll }
    data.items[2].recovery = { mp = 100 }
    data.items[#data.items + 1] = { item_id = red, stack_max = 100, recovery = { hp = 50 } }
    data.items[#data.items + 1] = { item_id = special, stack_max = 100, recovery = { hpR = 50, mpR = 50 } }
    data.shops = { event, luna }
    game.world.map_id, game.character.level = event.map_id, 1
    game.character.max_hp, game.character.max_mp = 50, 5
    game.inventory.items = {}
    local catalog = supply.compile(data)
    local p = supply.plan(game, catalog, false)
    assert(p.items[special].count == 800 and #p.orders == 1 and not p.items[scroll] and not p.roles.scroll)
    assert(restock.choose(restock.new(), p, data.shops) == event)
    p = supply.plan(game, catalog, true)
    assert(restock.choose(restock.new(), p, data.shops) == luna)
    luna.reachable = false
    assert(restock.choose(restock.new(), p, data.shops) == event)
    local cycle = restock.new()
    local free = live(event, special, 0)
    p = supply.plan(game, catalog, false, event, free)
    assert(p.low and not p.safe_to_resume and not p.hp_item and not p.mp_item)
    assert(restock.step(cycle, p, event, free).kind == "next_shop")
    restock.skip(cycle, event, "visited")
    luna.reachable = true
    game.inventory.items[1] = { inventory_type = 2, slot = 1, item_id = food, quantity = 100 }
    p = supply.plan(game, catalog, false)
    assert(restock.choose(cycle, p, data.shops) == luna)
    game.world.map_id = luna.map_id
    assert(restock.choose(restock.new(), p, data.shops) == event) -- 旧盘点仍在活动商店地图。
    p = supply.plan(game, catalog, false)
    assert(restock.choose(restock.new(), p, data.shops) == luna)

    -- 每笔交易后重启主控，只有现场货单和最新背包，没有上一轮路径可达性。
    local window = live(luna, red, 25)
    window.buy_items[2] = { item_id = mp, unit_price = 50, bundle_quantity = 1 }
    luna.reachable, luna.cost = nil, nil
    game.character.mesos = 100000
    local bought = { [red] = 0, [mp] = 0 }
    for _ = 1, 4 do
        p = supply.plan(game, supply.compile(data), false, luna, window)
        assert(p.roles.hp.item_id == red and p.roles.mp.item_id == mp)
        local resumed = restock.new()
        local tx = restock.step(resumed, p, luna, window)
        assert(tx.kind == "buy" and bought[tx.item_id])
        bought[tx.item_id] = bought[tx.item_id] + tx.count
        game.character.mesos = game.character.mesos - tx.cost
        local slots = game.inventory.items
        local remaining = tx.count
        for _, row in ipairs(slots) do
            if row.item_id == tx.item_id then
                local delta = math.min(remaining, 100 - row.quantity)
                row.quantity, remaining = row.quantity + delta, remaining - delta
            end
        end
        while remaining > 0 do
            local count = math.min(remaining, 100)
            slots[#slots + 1] = { inventory_type = 2, slot = #slots + 1, item_id = tx.item_id, quantity = count }
            remaining = remaining - count
        end
        assert(restock.confirm(resumed, supply.plan(game, catalog, false)))
    end
    p = supply.plan(game, catalog, false)
    assert(p.complete and p.hp_item == red and p.mp_item == mp and bought[red] == 400 and bought[mp] == 400)

    -- 兼用药仅够一栏时，不重复抵扣，也不能因已有特殊药而忽略有价替代品。
    for i = 2, 9 do game.inventory.items[i] = nil end
    for i = 2, 5 do
        game.inventory.items[i] = { inventory_type = 2, slot = i, item_id = special, quantity = 100 }
    end
    luna.items[#luna.items + 1] = special
    window.buy_items[3] = { item_id = special, unit_price = 0, bundle_quantity = 1 }
    p = supply.plan(game, catalog, false, luna, window)
    assert(#p.orders == 2 and p.items[red].count == 200 and p.items[mp].count == 200)
    assert(p.safe_to_resume and not p.items[special], "共用库存先保两栏，不买零价药")
    game.inventory.items = { game.inventory.items[1] }
    p = supply.plan(game, catalog, false, luna, window)
    assert(p.items[red].count == 400 and p.items[mp].count == 400 and not p.items[special])
    window.buy_items[3].unit_price = 1
    window.buy_items[4] = window.buy_items[3]
    p = supply.plan(game, catalog, false, luna, window)
    assert(p.roles.hp.item_id == red and p.roles.mp.item_id == mp)
end

print("agent supply: ok")
