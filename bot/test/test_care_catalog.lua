package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local catalog = require("lib.care.catalog")
assert(catalog.food_id == 2120000)
assert(catalog.potion_skills.hp == "consumeHP" and catalog.potion_skills.mp == "consumeMP")

-- 以 Character/PetEquip 的标记和 Commodity 的单品 SN 核对覆盖、前置顺序及同槽外装数量。
local abilities = {
    { "pickupMeso", 1812000, 60100000 },
    { "pickupItem", 1812001, 60100004 },
    { "consumeHP", 1812002, 60100036 },
    { "consumeMP", 1812003, 60100038 },
    { "sweepForDrop", 1812004, 60100041 },
    { "longRange", 1812005, 60100042 },
    { "pickupOthers", 1812006, 60100040 },
    { "ignorePickup", 1812007, 60100064 },
}
local pets = {}
for _, preset in ipairs(catalog.presets) do
    local id, outfit = preset.pet_id, preset.equipment[1]
    assert(not pets[id] and id // 10000 == 500)
    pets[id] = preset
    assert(#preset.equipment == 1 and outfit // 10000 == 180)
    assert(#preset.innate == 0 and #preset.required == #abilities)
    local quotes = {
        [id] = { item_id = id, sn = assert(catalog.sn[id]), price = 10 },
        [outfit] = { item_id = outfit, sn = assert(catalog.sn[outfit]), price = 20 },
    }
    for i, ability in ipairs(abilities) do
        local name, item_id, sn = table.unpack(ability)
        assert(preset.required[i] == name and preset.skills[name] == item_id)
        quotes[item_id] = { item_id = item_id, sn = sn, price = i }
    end
    local plan = assert(catalog.plan(preset, quotes))
    local items = assert(catalog.items(preset))
    assert(#items == 10)
    for i, item in ipairs(items) do
        assert(item.item_id == plan.items[i].item_id and item.sn == plan.items[i].sn and item.price == nil)
    end
    assert(#plan.items == 10 and plan.total == 66)
    assert(plan.items[1].kind == "pet" and plan.items[1].item_id == id)
    assert(plan.items[10].kind == "equipment" and plan.items[10].item_id == outfit)
    for i, ability in ipairs(abilities) do
        local item = plan.items[i + 1]
        assert(item.kind == "skill" and item.skill == ability[1] and item.item_id == ability[2])
        assert(item.sn == ability[3] and item.price == i)
    end
end
assert(not pets[5000028] and not pets[5000047], "首次召唤时孵化，不能按原 ID 确认出战")
assert(pets[5000003].equipment[1] == 1802014 and pets[5000060].equipment[1] == 1802062)
assert(pets[5000002].equipment[1] == 1802013 and pets[5000005].equipment[1] == 1802013)

-- 假设已具备部分技能，核算时只需要缺失项的报价。不把这种夹具当作真实宠物能力。
local partial = {
    pet_id = 5000003,
    innate = { "consumeHP" },
    required = { "consumeHP", "consumeMP" },
    skills = { consumeMP = 1812003 },
    equipment = { 1802014 },
}
local quotes = {
    [5000003] = { item_id = 5000003, sn = 60000003, price = 8 },
    [1812003] = { item_id = 1812003, sn = 60100038, price = 5 },
    [1802014] = { item_id = 1802014, sn = 60100005, price = 3 },
}
local frozen = assert(catalog.plan(partial, quotes))
assert(#frozen.items == 3 and frozen.total == 16 and frozen.items[2].skill == "consumeMP")
quotes[1812003].price = 7
assert(catalog.plan(partial, quotes).total == 18 and frozen.items[2].price == 5)
assert(not catalog.plan(partial, nil))
for _, price in ipairs({ 0, -1, 1.2, "7", math.maxinteger }) do
    quotes[1812003].price = price
    assert(not catalog.plan(partial, quotes))
end
quotes[1812003] = { item_id = 1812002, sn = 60100038, price = 5 }
assert(not catalog.plan(partial, quotes))
quotes[1812003] = { item_id = 1812003, sn = 60100036, price = 5 }
assert(not catalog.plan(partial, quotes))
quotes[1812003] = nil
assert(not catalog.plan(partial, quotes))
partial.skills = {}
local plan, reason = catalog.plan(partial, quotes)
assert(not plan and reason == "incompatible_skill")

print("care catalog tests ok")
