local supply = require("lib.supply.plan")
local restock = require("lib.supply.restock")

local red, blue, gift, both, strong = 2000002, 2000006, 2000016, 2000004, 2001000
local arrow, bolt, star, bullet = 2060000, 2061000, 2070000, 2330000

local function fixture(weapon)
    local shop = { map_id = 1, npc_id = 1, items = { red, blue, arrow, bolt, star, bullet }, reachable = true }
    local other = { map_id = 1, npc_id = 2, items = { strong, blue, both }, reachable = true }
    local catalog = supply.compile({
        shops = { shop, other },
        items = {
            { item_id = red, stack_max = 100, recovery = { hp = 300 } },
            { item_id = blue, stack_max = 100, recovery = { mp = 300 } },
            { item_id = gift, stack_max = 100, recovery = { hp = 300 } },
            { item_id = 2000018, stack_max = 100, recovery = { mp = 300 } },
            { item_id = both, stack_max = 100, recovery = { hpR = 50, mpR = 50 } },
            { item_id = strong, stack_max = 100, recovery = { hp = 1000 } },
            { item_id = 2000001, stack_max = 100, recovery = { hp = 150 } },
            { item_id = 2000007, stack_max = 100, recovery = { hp = 400 }, mixed = true },
            { item_id = 2000008, stack_max = 100, recovery = { hp = 400 }, req_level = 41 },
            { item_id = arrow, stack_max = 1000 },
            { item_id = bolt, stack_max = 500 },
            { item_id = star, base_stack_max = 500, basic = true },
            { item_id = 2070015, base_stack_max = 1000, recharge_priced = false },
            { item_id = bullet, base_stack_max = 600, basic = true },
        },
    })
    local slots = {}
    local game = {
        world = { map_id = 1 },
        character = {
            status = "ok", id = 1, job = 410, level = 40, max_hp = 600, max_mp = 600,
            skills = {}, skills_complete = true, mesos = 100000, mesos_checksum_valid = true,
        },
        inventory = {
            status = "ok", checksums_valid = true, capacities = { ["2"] = 64 }, items = slots,
            equipped = weapon and { { slot = -11, item_id = weapon } } or {},
        },
    }
    local function add(id, count)
        local row = { inventory_type = 2, item_id = id, quantity = count, slot = #slots + 1 }
        slots[row.slot] = row
        return row
    end
    local function plan(demand, store, live)
        return supply.plan(game, catalog, false, store, live, true, demand)
    end
    return plan, add, game.character, shop, other, game.inventory
end

-- 双效药不是固定分配给某一栏。两栏各需 200 瓶、共用药 100 瓶时，15 本就能补齐。
do
    local plan, add = fixture()
    add(both, 100)
    local demand = {hp=200, mp=200}
    local p = plan(demand)
    assert(p.manual_missing == 150)
    assert(restock.slots_needed(p, "target", 15) == 0, "15 本与双效药已足够，不再为商店药另留一格")
    assert(restock.slots_needed(p, "target", 14) == 1)
    add(gift, 100); add(gift, 50); add(2000018, 100); add(2000018, 50)
    assert(plan(demand).complete and plan(demand).manual_missing == 0)
end

-- 只有红色奖励药有效，开书后原来分给红栏的双效药可以改给蓝栏。
do
    local plan, add, c = fixture()
    c.max_mp = 650
    add(both, 100); add(both, 100); add(both, 100)
    local p = plan({hp=200, mp=200})
    assert(p.manual_roles.hp and not p.manual_roles.mp and p.manual_missing == 100)
    assert(restock.slots_needed(p, "target", 10) == 0)
    add(gift, 100)
    assert(plan({hp=200, mp=200}).complete)
end

-- 同店可续堆时不为另一种药多占一格；指导书的额外奖励也不能挤掉留给箭的最后一格。
do
    local plan, add, _, shop, _, inv = fixture(1452000)
    shop.items[#shop.items + 1] = strong
    add(strong, 80)
    add(blue, 90)
    inv.capacities["2"] = 2
    local p = plan({hp=100, mp=100, family=2060, ammo=1000}, shop)
    assert(p.items[strong].count == 20 and not p.items[red])
    assert(restock.slots_needed(p) == 1 and restock.slots_needed(p, "hour", 2) == 1)
end

-- 只有红药在售，双恢复药必须留够蓝栏，不能因为先算红栏而漏补。
do
    local data = {items = {
        {item_id=red, stack_max=100, recovery={hp=300}},
        {item_id=both, stack_max=100, recovery={hp=300, mp=300}},
    }, shops = {{items={red}, reachable=true}}}
    local game = {character={id=42, status="ok", level=20, max_hp=500, max_mp=500},
        inventory={status="ok", checksums_valid=true, capacities={["2"]=24}, equipped={}, items={
            {inventory_type=2, item_id=both, slot=1, quantity=100},
            {inventory_type=2, item_id=both, slot=2, quantity=20},
        }}}
    local p = supply.plan(game, data, false, nil, nil, false, {hp=100, mp=100})
    assert(p.roles.mp.have == 100 and p.roles.hp.have == 20 and p.items[red].count == 80)
end

-- 分店采购不能把箭的一小时空格用来多买红药；实际余额只够一小时时两栏各分一半。
do
    local plan, add, c, shop, _, inv = fixture(1452000)
    local live = {npc_id=1, busy=false, buy_items={
        {item_id=red, bundle_quantity=1, unit_price=300},
        {item_id=blue, bundle_quantity=1, unit_price=300},
    }}
    shop.items = {red, blue}
    add(red,100); add(red,100); add(blue,100); add(blue,100); add(arrow,1000)
    inv.capacities["2"] = 6
    c.mesos = 1000000
    local p = plan({hp=400, mp=400, family=2060, ammo=4000}, shop, live)
    assert(restock.step(restock.new(), p, shop, live).kind == "next_shop")
    inv.capacities["2"], c.mesos = 24, 60000
    p = plan({hp=600, mp=600, family=2060, ammo=1000}, shop, live)
    assert(restock.step(restock.new(), p, shop, live).count == 100)
end

-- 开发服的旧白药带署名，不能假定最后一个空格加上旧堆 23 瓶余量就能买 114 瓶。
do
    local plan, add, _, shop, _, inv = fixture()
    add(red, 77); add(red, 100); add(red, 100); add(gift, 100); add(blue, 100); add(blue, 41)
    inv.capacities["2"] = 7
    local live = {npc_id=1, busy=false, buy_items={
        {item_id=red, bundle_quantity=1, unit_price=320}, {item_id=blue, bundle_quantity=1, unit_price=310}}}
    local p = plan({hp=491, mp=281}, shop, live)
    assert(p.items[red].count == 114 and p.free_slots == 1 and restock.slots_needed(p) > 1)
    local cycle = restock.new()
    assert(restock.step(cycle, p, shop, live, true).kind == "expand" and not cycle.pending)
    assert(restock.step(cycle, p, shop, live, false).count == 100)
    p.mesos = 0
    assert(restock.step(restock.new(), p, shop, live, true).kind == "next_shop")
end

-- 小药按总恢复量单列备用，不抵应急和正常续航；未兑换的书、增益药和等级不足的药不抵扣。
do
    local plan, add, c, shop, other = fixture()
    add(2430033, 80)
    add(2000001, 80)
    add(2000007, 80)
    add(2000008, 80)
    local reward = add(gift, 19)
    add(red, 21)
    add(blue, 100)
    local demand = { hp = 801, mp = 0, seconds = 120 }
    local p = plan(demand, shop)
    assert(p.demand == demand and p.low and not p.safe_to_resume)
    assert(p.roles.hp.have == 40 and p.roles.hp.low == 41 and p.roles.hp.target == 801)
    assert(p.roles.hp.backup == 80 * 150 // 240)
    assert(p.items[red].count == 761 and p.items[red].needed == 1 and p.items[red].hour == 361)
    assert(p.roles.mp.target == 100 and p.roles.mp.low == 20 and p.roles.mp.safe)
    assert(p.hp_item == gift and p.current_medicine[gift] and p.current_medicine[red])
    assert(p.current_medicine[2000001] and not p.current_medicine[2000007] and not p.current_medicine[2000008])
    assert(plan(nil, shop).roles.hp.missing == 60 and plan({}, shop).roles.hp.missing == 60)
    local live = { npc_id = 2, buy_items = { { item_id = strong, bundle_quantity = 1, unit_price = 100 } } }
    p = plan(demand, other, live)
    assert(p.items[strong].count == 761 and not p.items[red])
    add(strong, 61)
    for _ = 1, 7 do add(strong, 100) end
    assert(plan(demand, shop).complete and plan(demand, other, live).complete and plan(demand).complete)
    c.max_hp = 616 -- 日常可沿用白药，但不能新购不足半量的药。
    p = plan({ hp = 802 }, other, live)
    assert(p.roles.hp.have == 801 and p.items[strong].count == 1 and not p.medicines.hp[red])
    c.max_hp = 751
    assert(plan(demand, other, live).roles.hp.have == 761)
    c.max_hp, reward.quantity = 600, nil
    assert(plan(demand).unknown.hp == "quantity_unavailable")
end

-- 双效药先保两栏安全，再保一小时；两栏合单也只扣一次同号库存。
do
    local plan, add, _, _, shop = fixture()
    local live = { npc_id = 2, buy_items = { { item_id = both, bundle_quantity = 1, unit_price = 10 } } }
    local demand = { hp = 101, mp = 201 }
    add(gift, 10)
    add(blue, 15)
    local shared = add(both, 8)
    local p = plan(demand, shop, live)
    assert(#p.orders == 1 and p.items[both].count == 269 and p.items[both].needed == 7)
    assert(p.items[both].hour == 119 and p.roles.hp.have + p.roles.mp.have == 33)
    shared.quantity = 15
    p = plan(demand, shop, live)
    assert(p.safe_to_resume and p.roles.hp.have == 20 and p.roles.mp.have == 20)
    add(both, 100)
    add(both, 100)
    p = plan(demand, shop, live)
    assert(p.items[both].hour == 0 and p.items[both].count == 62)
    assert(p.roles.hp.missing + p.roles.mp.missing == 62)
    add(both, 62)
    assert(plan(demand, shop, live).complete and plan(demand).complete)
end

-- 只有一栏有样本，仍按同一顺序分配双效药；有书的另一栏不能停在安全线。
do
    local plan, add = fixture()
    add(2430033, 1)
    add(both, 25)
    local p = plan({ hp = 100 })
    assert(p.roles.hp.have == 20 and p.roles.hp.safe and p.roles.mp.have == 5)
    assert(p.roles.mp.missing == 95 and p.items[p.roles.mp.item_id].needed == 15)
end

do
    assert(supply.ammo_family(nil) == nil and supply.ammo_family(1302000) == nil)
    for weapon, family in pairs({ [1452000] = 2060, [1462000] = 2061, [1472063] = 0 }) do
        local plan, add = fixture(weapon)
        add(arrow, 10)
        add(bolt, 20)
        add(2060001, 90)
        local p = plan({ family = family, ammo = 4001 })
        local have = family == 0 and 120 or family == 2060 and 100 or 20
        local ammo = p.roles.ammo
        assert(not ammo.family and ammo.have == have and ammo.target == 4001 and ammo.low == 201)
        assert(p.items[ammo.item_id].hour == 2001 - have and ammo.missing == 4001 - have)
        assert(plan({ family = family, ammo = 0 }).roles.ammo.target == (family == 2061 and 500 or 1000))
        assert(plan({ family = 207, ammo = 5000 }).roles.ammo.target == plan().roles.ammo.target)
    end
end

do
    local plan, add, c, shop = fixture(1472000)
    c.skills["4100000"] = { level = 5 }
    local old = add(star, 0)
    add(2070015, 77)
    add(2070007, 800) -- 等级不足，不计容量。
    local demand = { family = 207, ammo = 1178 }
    local p = plan(demand)
    local ammo = p.roles.ammo
    assert(ammo.family == 207 and ammo.have == 77 and ammo.low == 59 and ammo.safe)
    assert(ammo.capacity == 627 and ammo.missing == 1101 and ammo.missing_groups == 2)
    local live = { npc_id = 1, busy = false, groups = { { item_id = star, capacity = 550, cost = 100 } } }
    local tx = restock.step(restock.new(), p, shop, live)
    assert(tx.kind == "buy_group" and tx.count == 1 and tx.target == 550)
    add(star, 550)
    assert(plan(demand).roles.ammo.missing_groups == 1)
    demand.ammo = 1177
    assert(plan(demand).roles.ammo.missing_groups == 0)
    old.quantity = 550
    assert(plan(demand).roles.ammo.missing == 0)
    c.skills, c.skills_complete = {}, false
    assert(plan(demand).unknown.ammo == "group_unavailable")
end

do
    local plan, add, c = fixture(1492000)
    c.job, c.level = 500, 10
    add(red, 400)
    add(blue, 400)
    for _ = 1, 8 do add(2330001, 500) end -- 30 级才可用，不能让一转枪手无弹可打。
    for _ = 1, 8 do add(2331000, 500) end
    local p = plan()
    assert(p.low and p.roles.ammo.have == 0 and p.roles.ammo.missing_groups == 8)
    assert(#p.orders == 1 and p.orders[1].item_id == bullet)
end

do
    local plan, add, c = fixture(1492000)
    c.job, c.skills["5200000"] = 520, { level = 10 }
    add(red, 100)
    add(blue, 100)
    add(2330002, 600)
    local demand = { family = 233, ammo = 0, hp = 0, mp = 0 }
    local ammo = plan(demand).roles.ammo
    assert(ammo.target == 700 and ammo.low == 35 and ammo.missing_groups == 1 and not ammo.safe)
    add(bullet, 700)
    add(bullet, 0)
    assert(plan(demand).complete) -- 达标不再逐槽追充。
    demand.ammo = 1400
    local p = plan(demand)
    assert(#p.orders == 1 and p.orders[1].kind == "recharge" and p.roles.ammo.missing_groups == 0)
end

print("supply targets: ok")
