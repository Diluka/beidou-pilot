package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local catalog = require("lib.care.catalog")
local startup = require("lib.care.startup")

-- 小白雪人及配套单件的开发服报价；总价 5800 + 16800 + 3200。
local snow = 5000020
local ids = {snow, 1812000, 1812001, 1812002, 1812003, 1812004, 1812005, 1812006, 1812007, 1802026}
local prices = {5800, 2400, 2400, 1800, 1800, 1800, 1800, 1800, 3000, 3200}
local function quote(credit)
    local result = {ok = true, status = "quoted", credit = credit, offers = {}, ambiguous_offers = {}}
    for i, id in ipairs(ids) do
        local row = {item_id = id, sn = catalog.sn[id], price = prices[i]}
        if id == 1802026 then
            result.ambiguous_offers[tostring(row.sn)] = row
        else
            result.offers[tostring(id)] = row
        end
    end
    for id, sn in pairs(catalog.sn) do
        if id // 10000 == 500 and id ~= snow then
            result.offers[tostring(id)] = {item_id = id, sn = sn, price = 100}
        end
    end
    return result
end

local original_random, draws = math.random, 0
math.random = function(n)
    draws = draws + 1
    assert(n == #catalog.presets)
    for i, preset in ipairs(catalog.presets) do
        if preset.pet_id == snow then return i end
    end
end

local function fresh()
    local care = {character_id = 9, generation = 6, active_count = 0, inventory_complete = true,
        pets = {}, login_equipment = {}}
    local game = {character = {id = 9, pet_care = care}, inventory = {status = "ok", checksums_valid = true, items = {}}}
    return {kind = "pet", auto = true, purchase = true}, game, care
end

-- 每步都经过终态边界：只允许基本值、按字符串还原键，计入交接外层并预留足够余量。
local max_nodes, max_depth = 0, 0
local function resume(job, game, op, result)
    local nodes = 0
    local function copy(value, depth)
        nodes = nodes + 1
        max_depth = math.max(max_depth, depth)
        assert(depth <= 6 and nodes <= 60)
        if type(value) ~= "table" then
            assert(type(value) == "number" or type(value) == "boolean" or (type(value) == "string" and #value <= 4096))
            return value
        end
        local object = {}
        for k, v in pairs(value) do object[tostring(k)] = copy(v, depth + 1) end
        return object
    end
    local wire = copy({done = true, kind = "agent_operation", character_id = 9, map_id = 10000,
        scene_generation = 5, operation = op, resume = job}, 1)
    max_nodes = math.max(max_nodes, nodes)
    local action, reason = startup.step(wire.resume, game, wire.operation, result)
    return wire.resume, action, reason
end

for _, status in ipairs({"claimed", "already_claimed", "rejected"}) do
    local job, game = fresh()
    local before = draws
    local op = startup.step(job, game, {kind = "pet_offers_login"}, quote(25799))
    assert(op.kind == "claim_newbie")
    job, op = resume(job, game, op, {ok = status ~= "rejected", status = status})
    assert(op.kind == "pet_offers")
    local reason
    job, op, reason = resume(job, game, op, quote(status == "claimed" and 25800 or 25799))
    if status == "claimed" then
        assert(op.kind == "pet_buy" and op.item_id == snow and op.credit == 25800)
    else
        assert(not op and reason == "insufficient_credit")
    end
    assert(draws == before + 1)
end

do
    local job, game = fresh()
    local claim = startup.step(job, game, {kind = "pet_offers"}, quote(0))
    local op
    job, op = resume(job, game, claim, {ok = true, status = "claimed"})
    local changed = quote(30000)
    changed.offers["1812000"].price = 2399
    local _, next_op, reason = resume(job, game, op, changed)
    assert(not next_op and reason == "offer_changed")
end

for _, issue in ipairs({"known_pet", "cash_only", "equipped", "gear", "incomplete", "checksum", "identity", "locker"}) do
    local job, game, care = fresh()
    local result, before = quote(30000), draws
    if issue == "known_pet" then care.pets[1] = {item_id = snow, slot = 1, instance = "4", active = false} end
    if issue == "known_pet" or issue == "cash_only" then
        game.inventory.items[1] = {inventory_type = 5, slot = 1, item_id = snow}
    end
    if issue == "equipped" then care.login_equipment["23"] = 1812000 end
    if issue == "gear" then game.inventory.equipped = {{inventory_type = 1, slot = -23, item_id = 1812000}} end
    if issue == "incomplete" then care.inventory_complete = false end
    if issue == "checksum" then game.inventory.checksums_valid = false end
    if issue == "identity" then care.character_id = 10 end
    if issue == "locker" then result = {ok = true, status = "stored_in_locker"} end
    local action, reason = startup.step(job, game, {kind = "pet_offers"}, result)
    assert(not action and reason and reason ~= "ready" and before == draws)
end

local function run(issue)
    local job, game, care = fresh()
    local items, credit, before = game.inventory.items, 25800, draws
    local op, reason = startup.step(job, game, {kind = "pet_offers"}, quote(credit))
    local function advance(result)
        local previous = op
        job, op, reason = resume(job, game, op, result)
        if not op then
            assert(reason and not startup.step(job, game, previous, result))
        end
        assert(draws == before + 1)
    end
    for i, id in ipairs(ids) do
        assert(op.kind == "pet_buy" and op.item_id == id and op.sn == catalog.sn[id] and op.pet_id == snow)
        assert(op.price == prices[i] and op.credit == credit)
        credit = credit - op.price
        local slot = i == 1 and 1 or i - 1
        items[i] = {inventory_type = i == 1 and 5 or 1, slot = slot, item_id = id}
        care.generation = care.generation + 2
        if i == 1 then care.pets[1] = {item_id = id, slot = 1, instance = "4", active = false, fullness = 100} end
        local result = {ok = true, status = "delivered", item_id = id, sn = op.sn, price = op.price,
            slot = slot, instance = tostring(i + 3), credit_after = credit}
        if issue == "oversize" and i == 1 then
            care.pets[1].instance, result.instance = "4294967296", "4294967296"
        end
        if i == 2 then
            if issue == "instance" then care.pets[1].instance = "5" end
            if issue == "debit" then result.credit_after = credit + 1 end
            if issue == "receipt" then result.ok = false end
            if issue == "delivery" then result.slot = 2 end
            if issue == "missing" then items[i] = nil end
            if issue == "replay" then op.item_id = snow end
        end
        advance(result)
        if not op then return reason end
    end
    assert(credit == 0 and op.kind == "pet_summon" and op.item_id == snow and op.slot == 1)
    if issue ~= "inactive" then care.pets[1].active, care.active_count = true, 1 end
    advance({ok = true, status = "active"})
    if not op then return reason end
    for i = 2, #ids do
        assert(op.kind == "pet_wear" and op.item_id == ids[i] and op.slot == i - 1)
        assert(op.pet_id == snow and op.instance == 4)
        local result = {ok = true, status = "equipped", item_id = ids[i], slot = i - 1, pet_id = snow, instance = 4}
        table.remove(items, 2)
        care.login_equipment[tostring(i + 21)] = ids[i]
        if issue ~= "stale" then care.generation = care.generation + 2 end
        if issue == "wrong_pet" then result.instance = 5 end
        if issue == "lost_gear" and i == #ids then care.login_equipment["23"] = nil end
        advance(result)
        if not op then
            if reason == "ready" then assert(i == #ids and #items == 1) end
            return reason
        end
    end
    error("穿戴完毕后仍发出操作")
end

assert(run() == "ready")
assert(run("oversize") == "pet_instance_unknown")
for _, issue in ipairs({"instance", "debit", "receipt", "delivery", "missing", "replay", "inactive", "stale",
    "wrong_pet", "lost_gear"}) do
    assert(run(issue) ~= "ready", issue)
end
math.random = original_random
print(("pet startup passed: handoff max %d nodes, depth %d"):format(max_nodes, max_depth))
