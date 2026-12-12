package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local catalog = require("lib.care.catalog")
local pet = require("lib.care.pet")
local medicine = require("lib.care.medicine")
local supply = require("lib.supply.plan")

-- 小怪猫、八件功能装备与配饰。报价是观测夹具，非静态商城价格。
local cat = 5000003
local bundle = {cat, 1812000, 1812001, 1812002, 1812003, 1812004, 1812005, 1812006, 1812007, 1802014}
local function startup(credit)
    local chosen = false
    local state = pet.new(function(n)
        assert(not chosen and n == #catalog.presets)
        chosen = true
        for i, preset in ipairs(catalog.presets) do
            if preset.pet_id == cat then return i end
        end
        error("缺少小怪猫预设")
    end)
    local obs = {owned = false, nx_credit = credit, offers = {}}
    for i, id in ipairs(bundle) do
        obs.offers[id] = {item_id = id, sn = catalog.sn[id], price = i * 10}
    end
    return state, obs
end

for _, case in ipairs({
    {{}, "ownership_unknown"},
    {{owned = false, active = true}, "ownership_unknown"},
    {{owned = true, active = true}, "active"},
    {{owned = true, pet_id = cat}, "summon_unconfirmed"},
    {{owned = true, active = false}, "pet_unconfirmed"},
    {{owned = true, active = false, pet_id = 0}, "pet_unconfirmed"},
}) do
    local state = pet.new(function() error("不能选购") end)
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
    local state = pet.new(function() error("已有宠物不能选购") end)
    local obs = {owned = true, active = false, pet_id = cat}
    local summon = pet.step(state, obs)
    assert(summon.kind == "summon" and summon.pet_id == cat and not state.done)
    assert(not pet.step(state, obs))
    obs = case[1]
    obs.result = {seq = summon.seq, ok = true}
    assert(not pet.step(state, obs) and state.done and state.reason == case[2])
    assert(not pet.step(state, {owned = false}) and state.seq == 1)
end

do
    local state, obs = startup(550)
    obs.offers[1802014] = nil
    assert(not pet.step(state, obs) and state.done and state.seq == 0)
    state, obs = startup(nil)
    assert(not pet.step(state, obs) and state.reason == "credit_unknown" and state.seq == 0)
end

for _, balance in ipairs({549, false}) do
    local state, obs = startup(10)
    local claim = pet.step(state, obs)
    assert(claim.kind == "claim_newbie" and state.plan.total == 550)
    assert(not pet.step(state, obs))
    obs.result = {seq = claim.seq, ok = true}
    obs.nx_credit = balance or nil
    assert(not pet.step(state, obs) and state.done and state.seq == 1)
    obs.nx_credit = 1000
    assert(not pet.step(state, obs) and state.seq == 1)
end

do
    local state, obs = startup(549)
    local claim = pet.step(state, obs)
    obs.result, obs.nx_credit = {seq = claim.seq, ok = true}, 600
    obs.offers[1802014].price = 150
    assert(not pet.step(state, obs) and state.reason == "offer_changed")
    state, obs = startup(549)
    claim = pet.step(state, obs)
    obs.result, obs.nx_credit, obs.active = {seq = claim.seq, ok = true}, 600, true
    assert(not pet.step(state, obs) and state.reason == "ownership_changed")
end

local function settle(obs, action)
    obs.result = {seq = action.seq, ok = true, item_id = action.item_id, sn = action.sn,
        price = action.price, delivered = true}
    obs.nx_credit = obs.nx_credit - action.price
    obs.pet_id, obs.owned, obs.active = cat, true, false
end

for _, missing in ipairs({"delivered", "sn", "item_id", "price", "ok", "debit"}) do
    local state, obs = startup(550)
    local buy = pet.step(state, obs)
    assert(buy.kind == "buy" and buy.item_id == cat)
    settle(obs, buy)
    if missing == "debit" then obs.nx_credit = 550 else obs.result[missing] = nil end
    assert(not pet.step(state, obs) and state.reason == "purchase_unconfirmed")
    assert(not pet.step(state, obs) and state.seq == 1)
end

for _, matches in ipairs({true, false}) do
    local state, obs = startup(550)
    local purchase = pet.step(state, obs)
    settle(obs, purchase)
    obs.result.delivery, obs.result.instance = "locker", "pet-receipt"
    local transfer = pet.step(state, obs)
    assert(transfer.kind == "withdraw" and transfer.item_id == cat and transfer.instance == "pet-receipt")
    assert(not pet.step(state, obs))
    obs.result = {seq = transfer.seq, ok = true, in_inventory = true, item_id = cat,
        instance = matches and "pet-receipt" or "other-receipt"}
    local next_action = pet.step(state, obs)
    if matches then
        assert(next_action.kind == "buy" and next_action.item_id == bundle[2])
    else
        assert(not next_action and state.reason == "withdraw_unconfirmed")
    end
end

local function buy_all()
    local state, obs = startup(549)
    local claim = pet.step(state, obs)
    obs.result, obs.nx_credit = {seq = claim.seq, ok = true}, 550
    for i, id in ipairs(bundle) do
        local buy = pet.step(state, obs)
        assert(buy.kind == "buy" and buy.item_id == id and buy.price == i * 10)
        assert(not pet.step(state, obs)) -- 上一单回执不能重复推进
        settle(obs, buy)
    end
    assert(obs.nx_credit == 0)
    local summon = pet.step(state, obs)
    assert(summon.kind == "summon" and summon.pet_id == cat)
    obs.result, obs.active, obs.equipment = {seq = summon.seq, ok = true}, true, {}
    for i = 2, #bundle do obs.equipment[bundle[i]] = false end
    return state, obs
end

do
    local state, obs = buy_all()
    for i = 2, #bundle do
        local equip = pet.step(state, obs)
        assert(equip.kind == "equip" and equip.pet_id == cat and equip.item_id == bundle[i])
        obs.result = {seq = equip.seq, ok = true}
        obs.equipment[equip.item_id] = true
    end
    assert(not pet.step(state, obs) and state.done and state.reason == "ready")
    state, obs = buy_all()
    obs.active = false
    assert(not pet.step(state, obs) and state.reason == "summon_unconfirmed")
    state, obs = buy_all()
    obs.equipment = nil
    assert(not pet.step(state, obs) and state.reason == "equip_unconfirmed")
    state, obs = buy_all()
    local equip = pet.step(state, obs)
    obs.result = {seq = equip.seq, ok = true}
    assert(not pet.step(state, obs) and state.reason == "equip_unconfirmed")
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
