package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local loader = require("lib.agent.supply_catalog")
local plan = require("lib.supply.plan")

local text = "1\t2120000\t7\t1\n"
    .. "2000001\t100\t0\t150\t0\t0\t0\n"
    .. "2000002\t150\t10\t0\t0\t50\t25\n"
    .. "2030000\t100\t0\t0\t0\t0\t0\n"
    .. "2060000\t2000\t0\t0\t0\t0\t0\n"
    .. "2070000\t500\t10\t0\t0\t0\t0\t1\n"
    .. "2120000\t200\t0\t0\t0\t0\t0\n"
    .. "2330000\t800\t10\t0\t0\t0\t0\t0\n"
    .. "1\t10\t20\t3\t2000001\t2030000\t2120000\n"

local path = os.tmpname()
local function read(contents)
    local file = assert(io.open(path, "wb"))
    assert(file:write(contents))
    assert(file:close())
    return loader.read(path)
end

local data = assert(read(text))
local mixed = assert(read((text:gsub("150\t0\t0\t0\n", "150\t0\t0\t0\t1\n"))))
assert(mixed.items[1].mixed and not mixed.items[2].mixed)
assert(data.food_id == 2120000 and not data.by_id and #data.items == 7 and #data.shops == 1)
local catalog = plan.compile(data)
local items = catalog.by_id
assert(#catalog.medicines == 2 and items[2000001].recovery.hp == 150 and items[2000001].stack_max == 100)
assert(items[2000002].req_level == 10 and items[2000002].recovery.hpR == 50 and items[2000002].recovery.mpR == 25)
assert(items[2030000].stack_max == 100 and items[2060000].stack_max == 2000 and items[2120000].stack_max == 200)
assert(items[2070000].base_stack_max == 500 and not items[2070000].stack_max and items[2070000].basic)
assert(items[2330000].base_stack_max == 800 and not items[2330000].stack_max and items[2330000].basic)
assert(items[2070000].recharge_priced and items[2330000].recharge_priced == false)
assert(read((text:gsub("2120000\n$", "2330000\n"))).shops[1].recharge)
local shop = catalog.shops[1]
assert(shop.map_id == 1 and shop.npc_id == 10 and shop.shop_id == 20 and shop.recharge == false)
assert(catalog.sold[2000001] and not catalog.sold[2000002] and catalog.sold[2120000])
local items_only = "2\t2120000\t7\t0\n" .. text:match("^[^\n]+\n(.*)1\t10\t20\t3\t")
local care = plan.compile(assert(read(items_only)))
assert(#care.shops == 0 and #care.medicines == 2 and care.by_id[2120000].stack_max == 200)
assert(not data.commerce and not next(shop.accepts) and #shop.equipment == 0)

-- 真实目录的交易行仅增加到版本 3；只有收购或只卖装备的普通店均保留。
local fingerprint = ("0a"):rep(16)
local projection = "3\t2120000\t1\t3\n"
    .. "2120000\t200\t0\t0\t0\t0\t0\n"
    .. "1\t10\t20\t1\t2120000\t7\n"
    .. "1\t11\t21\t0\t0\t1322007\n"
    .. "1\t12\t22\t0\t4\n"
local extra = "ok\t42\t100000\t1000\t300\t1\t9\t1322007\t4000009\n" .. fingerprint .. "\n"
    .. "2000001\t0\thp=150\tmpR=50\n"
    .. "2020001\t0\tbuff=1\tspecial=1\n"
    .. "2020002\t0\tmoveTo=0\n"
    .. "2020003\t64\tother=1\n"
    .. "2020005\t0\n"
    .. "1322007\t0\t-11\t7\t4\t10\t0\t12\t0\t0\t0\t0\t0\t0\t0\t0\t0\t0\t5\t0\t0\t0\t0\t0\t0\t-1\t0\t150842304000000000\n"
    .. "1322009\t8\n"
    .. "etc\t0\t4000009\t4000011\n"
    .. "etc\t16\t4000012\n"
local extended = assert(read(projection .. extra))
local supply, equipment, etc = table.unpack(extended.shops)
assert(supply.accepts[1] and supply.accepts[2] and supply.accepts[4] and not supply.accepts[3])
assert(#equipment.items == 0 and not next(equipment.accepts) and equipment.equipment[1] == 1322007)
assert(etc.accepts[4] and not etc.accepts[1] and #etc.equipment == 0)
-- 本角色不需要另一类弹药的物品表。充值资格本身不增加可买商品或收购授权。
local recharge_only = assert(read(projection:gsub("22\t0\t4\n", "22\t0\t8\n") .. extra)).shops[3]
assert(recharge_only.recharge and not next(recharge_only.accepts) and #recharge_only.items == 0)
local both = assert(read(projection:gsub("22\t0\t4\n", "22\t0\t12\n") .. extra)).shops[3]
assert(both.recharge and both.accepts[4] and not both.accepts[2])
local c = extended.commerce
assert(not c.blocked and c.reserved[fingerprint] and c.item_ids[1322007] and c.item_ids[4000009])
assert(c.max_count == 42 and c.max_proceeds == 100000 and c.equipment_max_cost == 1000
    and c.equipment_mesos_reserve == 300)
local facts = c.items
assert(facts[4000009].info.known and not facts[4000010] and facts[4000011].info.known and facts[4000012].info.notSale == 1)
assert(facts[2000001].spec.hp == 150 and facts[2000001].spec.mpR == 50 and not facts[2000001].spec.buff)
assert(facts[2020001].spec.buff and facts[2020001].spec.special and facts[2020002].spec.moveTo == 0 and facts[2020003].spec.other)
assert(facts[2020003].info.onlyEquip == 1 and not facts[2020005].spec)
local gear = facts[1322007].equipment
assert(facts[1322007].item_id == 1322007 and gear.ordinary and gear.facts_complete and gear.requirements_known)
assert(gear.body_slots[1] == -11 and gear.destination_slot == -11 and gear.weapon_category == 132)
assert(gear.remaining_upgrade_slots == 7 and gear.upgrade_count == 0 and gear.attack_speed == 4)
assert(gear.requirements.level == 10 and gear.requirements.strength == 12 and gear.requirements.pop == 0)
assert(gear.weapon_attack == 5 and gear.speed == -1 and gear.strength == 0 and gear.expiration == "150842304000000000")
assert(not facts[1322009].equipment and facts[1322009].info.tradeBlock == 1)
local blocked = assert(read(projection .. "legacy_cleanup_pending\t100\t100000\t0\t0\t0\t0\n"))
assert(blocked.commerce.blocked == "legacy_cleanup_pending" and blocked.items[1].item_id == 2120000)
local defaults = assert(read(projection .. "ok\t10000\t1000000\t0\t0\t0\t0\n"))
assert(defaults.commerce.max_count == 10000 and defaults.commerce.max_proceeds == 1000000)

local pickups = "ok\t42\t100000\t0\t0\t0\t10\t3010019\n"
    .. "plain\t0\t2030000\t2030004\t2030007\t2030019\t2030020\t2044901\t2101001\n"
    .. "plain\t8\t3010019\n"
    .. "plain\t1\t2044904\n"
    .. "etc\t8192\t4000015\n"
    .. "ammo\t0\t2070005\t10000\t22\n"
    .. "ammo\t0\t2070006\t20000\t26\n"
    .. "ammo\t0\t2330000\t250\t10\n"
    .. "ammo\t24\t2070015\t1\t0\n"
    .. "arrow\t0\t2060000\t2061000\n"
    .. "arrow\t8\t2060005\n"
local all = plan.compile(assert(read(projection:gsub("22\t0\t4\n", "22\t0\t16\n") .. pickups)))
local setup = all.shops[3]
assert(setup.accepts[3] and not setup.accepts[1] and not setup.accepts[2] and not setup.accepts[4] and not setup.recharge)
assert(all.accepts[3] and all.commerce.item_ids[3010019])
for _, id in ipairs({2030000, 2030004, 2030007, 2030019, 2030020, 2044901, 2101001, 3010019}) do
    assert(all.commerce.items[id].info.known and all.commerce.items[id].info.plain and not all.by_id[id])
end
assert(all.commerce.items[3010019].info.tradeBlock == 1 and all.commerce.items[2044904].info.quest == 1)
assert(all.commerce.items[4000015].info.pquest == 1 and not all.commerce.items[4000015].info.plain)
for _, id in ipairs({2070005, 2070006, 2330000, 2070015, 2060000, 2061000, 2060005}) do
    local info = all.commerce.items[id].info
    assert(info.known and not info.plain and not all.by_id[id] and not all.sold[id])
    if id // 10000 == 206 then assert(info.arrow and not info.ammo) else assert(info.ammo and not info.arrow) end
end
assert(all.commerce.items[2070015].info.notSale == 1 and all.commerce.items[2070015].info.tradeBlock == 1)
assert(all.commerce.items[2070006].info.base_price == 20000 and all.commerce.items[2070006].info.unit_ticks == 26)
assert(all.commerce.items[2330000].info.base_price == 250 and all.commerce.items[2330000].info.unit_ticks == 10)
assert(all.commerce.items[2060005].info.tradeBlock == 1)

for _, invalid in ipairs({
    projection, projection .. extra .. "junk\n", projection:gsub("2120000\t7\n", "2120000\t32\n") .. extra,
    projection .. pickups:gsub("2044901", "2030000"), projection .. pickups:gsub("2101001", "2070000"),
    projection .. pickups:gsub("4000015", "3010063"), projection .. pickups:gsub("2044901", "4000000"),
    projection .. pickups:gsub("2070006", "2060001"), projection .. pickups:gsub("2330000", "2040804"),
    projection .. pickups:gsub("2060000", "2062000"), projection .. pickups:gsub("2060000", "2070001"),
    projection .. pickups:gsub("2070005", "2330000"), projection .. pickups:gsub("ammo\t24", "plain\t24"),
    projection .. pickups:gsub("2070006\t20000\t26", "2070006"),
    projection .. pickups:gsub("2070006\t20000\t26", "2070006\t20000\t-1"),
    projection .. pickups:gsub("2070006\t20000\t26", "2070006\t0.1\t26"),
    projection:gsub("1322007", "2000001") .. extra, projection .. extra:gsub("hp=150", "hp=1e3"),
    projection .. extra:gsub("other=1", "bad=1"), projection .. extra:gsub("100000", "100001"),
    projection .. extra:gsub("ok\t42\t", "ok\t2001\t"),
    projection .. "ok\t10000\t100000\t0\t0\t0\t0\n", projection .. "ok\t2000\t1000000\t0\t0\t0\t0\n",
    projection .. extra:gsub(fingerprint, "123"), projection .. extra:gsub("4000011", "4000009"),
    projection .. extra:gsub("150842304000000000", "?"), projection .. extra:gsub("\t9\t1322007", "\t10\t1322007"),
}) do
    local result, reason = read(invalid)
    assert(result == nil and reason == "supply_catalog_invalid")
end

for _, invalid in ipairs({
    text:gsub("0\t1\n2120000", "0\t2\n2120000"), text:gsub("0\t1\n2120000", "0\n2120000"),
    "2\t2120000\t0\t0\n", items_only:gsub("^2", "1"),
    "", "return {}\n", text:sub(1, -2), text .. "1\n", text:gsub("^1", "2"), text:gsub("100", "0", 1),
    text:gsub("2000002", "2000001"), text:gsub("150", "1e3"), text:gsub("150", "\t150"),
    text:gsub("150", "2147483648"), text:gsub("2120000\n$", "2120001\n"), (text:gsub("\t3\t", "\t2\t")),
}) do
    local result, reason = read(invalid)
    assert(result == nil and reason == "supply_catalog_invalid")
end
assert(os.remove(path))
local missing, reason = loader.read(path)
assert(missing == nil and reason == "supply_catalog_unavailable")
