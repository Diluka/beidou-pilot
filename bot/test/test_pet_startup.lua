package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local catalog = require("lib.care.catalog")
local startup = require("lib.care.startup")

-- 小白雪人及配套单件的开发服报价；总价 5800 + 16800 + 3200。
local snow = 5000020
local ids = {snow, 1812000, 1812001, 1812002, 1812003, 1812004, 1812005, 1812006, 1812007, 1802026}
local prices = {5800, 2400, 2400, 1800, 1800, 1800, 1800, 1800, 3000, 3200}
local zero, quoted = "", ""
for i, id in ipairs(ids) do
    zero = zero .. ("%d:%d:0;"):format(id, catalog.sn[id])
    quoted = quoted .. ("%d:%d:%d;"):format(id, catalog.sn[id], prices[i])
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
        pets = {}, equipment = {}}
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
    if action then
        assert(startup.validate(wire.resume, game, action))
    else
        assert(reason and not startup.step(wire.resume, game, wire.operation, result))
        assert(not startup.begin(wire.resume, game))
    end
    return wire.resume, action, reason
end

local function delivery(game, active)
    local care = game.character.pet_care
    care.generation, care.active_count = care.generation + 2, active and 1 or 0
    care.pets[1] = {item_id = snow, slot = 1, instance = "4", active = active}
    local result = {ok = true, status = "delivered_set", character_id = 9, manifest = quoted,
        credit = 25800, credit_after = 0, items = {}}
    local credit = result.credit
    for i, id in ipairs(ids) do
        local slot = i == 1 and 1 or i - 1
        game.inventory.items[i] = {inventory_type = i == 1 and 5 or 1, slot = slot, item_id = id}
        credit = credit - prices[i]
        result.items[i] = {item_id = id, sn = catalog.sn[id], price = prices[i], slot = slot,
            instance = tostring(i + 3), credit_after = credit}
    end
    return result
end

for _, status in ipairs({"claimed", "already_claimed", "rejected", "unconfirmed", "changed", "partial", "enough"}) do
    local job, game, care = fresh()
    local before = draws
    local op = assert(startup.begin(job, game, true))
    assert(op.kind == "pet_set_login" and op.manifest == zero and startup.validate(job, game, op))
    assert(not startup.begin(job, game))
    local short = {ok = true, status = "insufficient_credit", character_id = 9, manifest = quoted, credit = 25799}
    if status == "partial" then short.items = {{item_id = snow}} end
    if status == "enough" then short.credit = 25800 end
    care.generation = care.generation + 2
    job, op = resume(job, game, op, short)
    if status == "partial" or status == "enough" then
        assert(not op)
    else
        assert(op.kind == "claim_newbie")
        local claim = status == "changed" and "claimed" or status
        job, op = resume(job, game, op, {ok = claim ~= "rejected", status = claim})
        if status == "unconfirmed" then
            assert(not op)
        else
            assert(op.kind == "pet_set" and op.manifest == quoted)
            local reason
            if status == "claimed" then
                job, op = resume(job, game, op, delivery(game, false))
                assert(op.kind == "pet_summon")
            else
                care.generation = care.generation + 2
                if status == "changed" then short.manifest = quoted:gsub(":2400;", ":2399;", 1) end
                job, op, reason = resume(job, game, op, short)
                assert(not op and reason == (status == "changed" and "offer_changed" or "insufficient_credit"))
            end
        end
    end
    assert(draws == before + 1)
end

for _, issue in ipairs({"known_pet", "cash_only", "equipped", "gear", "incomplete", "checksum", "identity", "unknown"}) do
    local job, game, care = fresh()
    local before = draws
    if issue == "known_pet" then care.pets[1] = {item_id = snow, slot = 1, instance = "4", active = false} end
    if issue == "known_pet" or issue == "cash_only" then
        game.inventory.items[1] = {inventory_type = 5, slot = 1, item_id = snow}
    end
    if issue == "equipped" then care.equipment["23"] = 1812000 end
    if issue == "gear" then game.inventory.equipped = {{inventory_type = 1, slot = -23, item_id = 1812000}} end
    if issue == "incomplete" then care.inventory_complete = false end
    if issue == "checksum" then game.inventory.checksums_valid = false end
    if issue == "identity" then care.character_id = 10 end
    if issue == "unknown" then care.equipment = nil end
    local action, reason = startup.begin(job, game)
    assert(not action and reason and before == draws)
end

do
    local job, game, care = fresh()
    local op = assert(startup.begin(job, game))
    care.generation = care.generation + 2
    local _, action, reason = resume(job, game, op, {ok = true, status = "stored_in_locker", character_id = 9})
    assert(not action and reason == "stored_in_locker")
end

local function wear(game, i)
    local row = table.remove(game.inventory.items, 2)
    assert(row.item_id == ids[i])
    game.character.pet_care.equipment[tostring(i + 21)] = ids[i]
    return {ok = true, status = "equipped", item_id = ids[i], slot = i - 1, pet_id = snow, instance = 4}
end

local function run(issue)
    local job, game, care = fresh()
    local items, before = game.inventory.items, draws
    local op, reason = startup.begin(job, game)
    assert(op.kind == "pet_set" and op.manifest == zero and startup.validate(job, game, op))
    local result = delivery(game, issue == "active")
    assert(not startup.validate(job, game, op))
    if issue == "oversize" then care.pets[1].instance, result.items[1].instance = "4294967296", "4294967296" end
    if issue == "instance" then care.pets[1].instance = "5" end
    if issue == "debit" then result.items[4].credit_after = result.items[4].credit_after + 1 end
    if issue == "balance" then result.credit_after = 1 end
    if issue == "receipt" then result.ok = false end
    if issue == "delivery" then result.items[2].slot = 2 end
    if issue == "missing" then items[10] = nil end
    if issue == "replay" then op.manifest = quoted end
    if issue == "wrong_id" then result.items[2].item_id = 1812001 end
    if issue == "wrong_sn" then result.items[3].sn = catalog.sn[1812000] end
    if issue == "price" then result.items[8].price = 1801 end
    if issue == "zero" then result.manifest = zero end
    if issue == "malformed" then result.manifest = quoted .. "x" end
    if issue == "wrong_actor" then result.character_id = 10 end
    if issue == "bad_serial" then result.items[8].instance = 3 end
    if issue == "truncated" then result.items[10] = nil end
    if issue == "old_generation" then care.generation = 6 end
    job, op, reason = resume(job, game, op, result)
    assert(draws == before + 1)
    if not op then return reason end
    if issue ~= "active" then
        assert(op.kind == "pet_summon" and op.item_id == snow and op.slot == 1)
        if issue ~= "inactive" then care.pets[1].active, care.active_count = true, 1 end
        job, op, reason = resume(job, game, op, {ok = true, status = "active"})
        if not op then return reason end
    end
    for i = 2, #ids do
        assert(op.kind == "pet_wear" and op.item_id == ids[i] and op.slot == i - 1)
        assert(op.pet_id == snow and op.instance == 4)
        result = wear(game, i)
        if issue == "changed_generation" then care.generation = care.generation + 2 end
        if issue == "wrong_pet" then result.instance = 5 end
        if issue == "lost_gear" and i == #ids then care.equipment["23"] = nil end
        if issue == "moved_gear" and i == 3 then care.equipment["44"], care.equipment["23"] = ids[2], nil end
        if issue == "moved_bag" then items[2].slot = 18 end
        if issue == "replaced" then items[#items + 1] = {inventory_type = 1, slot = 1, item_id = 1000000} end
        if issue == "stale" then care.equipment = {} end
        if issue == "old_op" and i == 3 then op.item_id = ids[2] end
        job, op, reason = resume(job, game, op, result)
        if not op then
            if reason == "ready" then assert(i == #ids and #items == 1) end
            return reason
        end
    end
    error("穿戴完毕后仍发出操作")
end

assert(run() == "ready" and run("active") == "ready")
assert(run("oversize") == "pet_instance_unknown")
for _, issue in ipairs({"instance", "debit", "balance", "receipt", "delivery", "missing", "replay", "inactive", "stale",
    "wrong_pet", "lost_gear", "moved_gear", "moved_bag", "replaced", "old_op", "changed_generation", "old_generation",
    "wrong_id", "wrong_sn", "price", "zero", "malformed", "wrong_actor", "bad_serial", "truncated"}) do
    assert(run(issue) ~= "ready", issue)
end

-- 中断后只从完整套装的实际穿戴前缀续接；证据不足不触碰原作业。
for _, issue in ipairs({"start", "prefix", "complete", "gap", "absent", "duplicate", "unknown", "inactive", "extra"}) do
    local job, game, care = fresh()
    local before, items = draws, game.inventory.items
    delivery(game, issue ~= "inactive")
    local first = issue == "start" and 2 or issue == "complete" and 11 or 5
    for i = 2, first - 1 do wear(game, i) end
    if issue == "gap" then care.equipment["23"], items[2].item_id = ids[5], ids[2] end
    if issue == "absent" then items[2] = nil end
    if issue == "duplicate" then items[2].item_id = ids[2] end
    if issue == "unknown" then care.pets[1].item_id, items[1].item_id = 5000028, 5000028 end
    if issue == "extra" then items[#items + 1] = {inventory_type = 1, slot = 18, item_id = 1802014} end
    local op = startup.resume_wear(job, game)
    if issue == "prefix" or issue == "start" then
        assert(job.startup.resume_only and not job.startup.manifest and startup.validate(job, game, op))
        local reason
        for i = first, #ids do
            assert(op.kind == "pet_wear" and op.item_id == ids[i] and op.slot == i - 1)
            job, op, reason = resume(job, game, op, wear(game, i))
        end
        assert(not op and reason == "ready")
    else
        assert(not op and not job.startup, issue)
    end
    assert(draws == before)
end
math.random = original_random
print(("pet startup passed: handoff max %d nodes, depth %d"):format(max_nodes, max_depth))
