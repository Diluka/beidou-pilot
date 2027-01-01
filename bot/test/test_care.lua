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

-- 召唤已有宠物不要求配齐装备。
do
    local summon = pet.step(pet.new(), {owned = true, active = false, pet_id = cat})
    assert(summon.kind == "summon" and summon.pet_id == cat)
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
    return {now = 0, owned = true, active = true, instance = 4, configurable = {hp = true, mp = true},
        slots = {hp = hp, mp = mp}, fullness = 70, supply = plan}
end

do
    local state, obs = medicine.new(), observe(1, 50, 10)
    medicine.observe(state, obs)
    assert(not next(state.due) and obs.supply.low and state.checks.hp == "correct")
    obs.slots.hp, obs.slots.mp = 0, hp
    obs.now = 9
    medicine.observe(state, obs)
    assert(not next(state.due))
    obs.now = 10
    medicine.observe(state, obs)
    assert(state.due.hp and state.due.mp and not state.due.feed)
    local red = medicine.step(state, obs, "hp")
    assert(red.kind == "set_potion" and red.slot == "hp" and red.item_id == hp)
    assert(not medicine.step(state, obs, "hp"))
    medicine.unconfirmed(state, {kind = "pet_hp", instance = 4, item_id = hp})
    obs.restocked = true
    medicine.observe(state, obs)
    assert(not state.due.hp and state.due.mp and state.checks.hp == "unconfirmed")
    obs.slots.mp = mp
    assert(not medicine.step(state, obs, "mp") and state.checks.mp == "correct")
    obs.slots.hp = hp
    medicine.observe(state, obs)
    assert(not state.unconfirmed.hp and state.checks.hp == "correct")
end

do
    local state, obs = medicine.new(), observe(nil, 50, 10)
    obs.slots = {hp = 0, mp = 0}
    medicine.observe(state, obs)
    local blue = medicine.step(state, obs, "mp")
    assert(obs.supply.low and not obs.supply.hp_item and blue.slot == "mp")
end

do
    local state, obs = medicine.new(), observe(50, 50, 10)
    obs.owned = false
    medicine.observe(state, obs)
    assert(not next(state.due))
    obs.owned, obs.restocked, obs.slots.mp = true, true, nil
    obs.configurable = {hp = false, mp = true}
    medicine.observe(state, obs)
    assert(not next(state.due) and state.checks.mp == "unknown")
    obs.slots.mp = 0
    medicine.observe(state, obs)
    assert(medicine.step(state, obs, "mp").slot == "mp")
end

do
    local state, obs = medicine.new(), observe(50, 50, 10)
    obs.configurable, obs.fullness = false, 69
    medicine.observe(state, obs)
    local feed = medicine.step(state, obs, "feed")
    assert(feed.kind == "feed" and feed.quantity == 1 and feed.item_id == food and not obs.supply.low)
    obs.now = 1
    obs.supply = observe(50, 50, 9).supply
    medicine.settle(state, {seq = feed.seq + 1, ok = true})
    assert(not medicine.step(state, obs, "feed") and state.checks.feed == "pending")
    medicine.settle(state, {seq = feed.seq, ok = true})
    assert(state.checks.feed == "confirmed" and obs.supply.low)
    obs.now, obs.restocked = 9, true
    medicine.observe(state, obs)
    assert(not state.due.feed)
    obs.now, obs.restocked = 10, nil
    medicine.observe(state, obs)
    feed = medicine.step(state, obs, "feed")
    assert(feed.kind == "feed")
    medicine.settle(state, {seq = feed.seq, ok = false})
    assert(state.checks.feed == "unconfirmed")
end

-- 喂食让位后从实际提交重新计时，不能在下一次定时核药时连续喂两次。
do
    local state, obs = medicine.new(), observe(50, 50, 10)
    obs.fullness = 30
    medicine.observe(state, obs)
    obs.now = 9
    local feed = medicine.step(state, obs, "feed")
    medicine.settle(state, {seq = feed.seq, ok = true})
    obs.now, obs.slots.hp = 10, 0
    medicine.observe(state, obs)
    assert(state.due.hp and not state.due.feed)
    obs.now = 19
    medicine.observe(state, obs)
    assert(state.due.feed)
end

-- 同一轮的三件需求可独立获选；排队期间已吃饱或撤掉挂件，不得按旧观察提交。
do
    local state, obs = medicine.new(), observe(50, 50, 10)
    obs.slots.hp, obs.slots.mp, obs.fullness = 0, 0, 69
    medicine.observe(state, obs)
    assert(state.due.hp and state.due.mp and state.due.feed and not state.pending)
    obs.fullness, obs.configurable.hp = 70, false
    assert(not medicine.step(state, obs, "feed"))
    assert(not medicine.step(state, obs, "hp"))
    assert(medicine.step(state, obs, "mp").slot == "mp")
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
    local state = medicine.new()
    medicine.observe(state, obs)
    assert(not next(state.due))
end

print("care: pet preparation, medicine and feeding passed")
