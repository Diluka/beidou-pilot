package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local catalog = require("lib.care.catalog")
local pet = require("lib.care.pet")
local medicine = require("lib.care.medicine")
local supply = require("lib.supply.plan")

local cat = 5000003

for _, case in ipairs({
    {{}, "ownership_unknown"},
    {{owned = false, active = true}, "ownership_unknown"},
    {{owned = true, active = true}, "active"},
    {{owned = true, pet_id = cat}, "summon_unconfirmed"},
    {{owned = true, active = false}, "pet_unconfirmed"},
    {{owned = true, active = false, pet_id = 0}, "pet_unconfirmed"},
}) do
    local state = pet.new()
    assert(not pet.step(state, case[1]) and state.done and state.reason == case[2])
    assert(not pet.step(state, {owned = false}))
end

-- 每次登录仅激活一次；核验已有宠物不要求配齐装备，不因观测变化转入首购。
for _, case in ipairs({
    {{owned = true, pet_id = cat, active = true}, "active"},
    {{owned = true, pet_id = cat, active = false}, "summon_unconfirmed"},
    {{owned = true, pet_id = cat}, "summon_unconfirmed"},
    {{owned = true, pet_id = 5000000, active = true}, "pet_unconfirmed"},
    {{owned = false}, "pet_unconfirmed"},
    {{}, "pet_unconfirmed"},
}) do
    local state = pet.new()
    local obs = {owned = true, active = false, pet_id = cat}
    local summon = pet.step(state, obs)
    assert(summon.kind == "summon" and summon.pet_id == cat and not state.done)
    assert(not pet.step(state, obs))
    obs = case[1]
    obs.result = {ok = true}
    assert(not pet.step(state, obs) and state.done and state.reason == case[2])
    assert(not pet.step(state, {owned = false}))
end

do
    local state = pet.new()
    local action = pet.step(state, {owned = false, purchase = true, login = true})
    assert(action.kind == "pet_set_login" and action.manifest == state.manifest)
    local rows = 0
    for id, sn in action.manifest:gmatch("(%d+):(%d+):0;") do
        rows = rows + 1
        assert(catalog.sn[tonumber(id)] == tonumber(sn))
        if rows == 1 then assert(tonumber(id) == state.pet_id) end
    end
    assert(rows == 10 and not pet.step(state, {owned = false, purchase = true}))
end

-- 直接使用统一补给的计划，验证在包用药、低库存和采购目标是不同事实。
local hp, mp, food = 2000000, 2000003, 2120000
local items = {
    {item_id = hp, stack_max = 100, recovery = {hp = 50}},
    {item_id = mp, stack_max = 100, recovery = {mp = 50}},
    {item_id = food, stack_max = 100},
}
local function observe(red, blue, count)
    local inventory = {status = "ok", checksums_valid = true, capacities = {["2"] = 24}, items = {}, equipped = {}}
    local quantities = {red, blue, count, 20}
    for slot, id in ipairs({hp, mp, food, 2030000}) do
        local quantity = quantities[slot]
        if quantity then
            inventory.items[#inventory.items + 1] = {inventory_type = 2, slot = slot, item_id = id, quantity = quantity}
        end
    end
    local game = {inventory = inventory, character = {id = 1, status = "ok", level = 10, max_hp = 100, max_mp = 100}}
    local plan = supply.plan(game, {food_id = food, items = items, shops = {{items = {hp, mp}}}}, true)
    return {now = 0, owned = true, active = true, configurable = true, slots = {hp = hp, mp = mp},
        fullness = 70, supply = plan}
end

do
    local state, obs = medicine.new(), observe(1, 50, 10)
    assert(not medicine.step(state, obs) and obs.supply.low and state.checks.hp == "correct")
    obs.slots.hp, obs.slots.mp = 0, hp
    obs.now = 9
    assert(not medicine.step(state, obs))
    obs.now = 10
    local red = medicine.step(state, obs)
    assert(red.kind == "set_potion" and red.slot == "hp" and red.item_id == hp)
    obs.restocked = true
    assert(not medicine.step(state, obs))
    obs.restocked = nil
    obs.result = {seq = red.seq, ok = true} -- 回读仍为空；本轮不重写，继续处理蓝药。
    local blue = medicine.step(state, obs)
    assert(state.checks.hp == "unconfirmed" and blue.slot == "mp" and blue.item_id == mp)
    obs.result, obs.slots.mp = {seq = blue.seq, ok = true}, mp
    assert(not medicine.step(state, obs) and state.checks.mp == "confirmed")
    assert(not medicine.step(state, obs))
end

do
    local state, obs = medicine.new(), observe(nil, 50, 10)
    obs.slots = {hp = 0, mp = 0}
    local blue = medicine.step(state, obs)
    assert(obs.supply.low and not obs.supply.hp_item and blue.slot == "mp")
    obs = observe(50, 50, 10)
    obs.now, obs.slots.hp, obs.restocked = 1, 0, true
    assert(not medicine.step(state, obs))
    obs.restocked, obs.result = nil, {seq = blue.seq, ok = true}
    assert(medicine.step(state, obs).item_id == hp)
    state = medicine.new()
    obs.owned = false
    assert(not medicine.step(state, obs))
    obs.result = nil
    obs.owned, obs.pet_ready, obs.slots.mp = true, true, nil
    obs.configurable = {hp = false, mp = true}
    assert(not medicine.step(state, obs) and state.checks.mp == "unknown")
    obs.slots.mp, obs.pet_ready, obs.restocked = 0, nil, true
    assert(medicine.step(state, obs).slot == "mp")
end

do
    local state, obs = medicine.new(), observe(50, 50, 10)
    obs.configurable, obs.fullness = false, 69
    local feed = medicine.step(state, obs)
    assert(feed.kind == "feed" and feed.quantity == 1 and feed.item_id == food and not obs.supply.low)
    obs.now, obs.result = 1, {seq = feed.seq, ok = true}
    obs.supply = observe(50, 50, 9).supply
    assert(not medicine.step(state, obs) and state.checks.feed == "confirmed" and obs.supply.low)
    obs.now, obs.restocked = 9, true
    assert(not medicine.step(state, obs))
    obs.now, obs.restocked = 10, nil
    feed = medicine.step(state, obs)
    assert(feed.kind == "feed")
    obs.result = {seq = feed.seq, ok = true}
    assert(not medicine.step(state, obs) and state.checks.feed == "unconfirmed")
end

for _, missing in ipairs({"fullness", "active", "owned", "food", "empty", "wrong_food"}) do
    local obs = observe(50, 50, 9)
    obs.fullness = 69
    if missing == "food" then
        obs.supply.roles.food = nil
    elseif missing == "empty" then
        obs.supply.roles.food.have = 0
    elseif missing == "wrong_food" then
        obs.supply.roles.food.item_id = hp
    else
        obs[missing] = nil
    end
    assert(not medicine.step(medicine.new(), obs))
end

print("care: pet preparation, medicine and feeding passed")
