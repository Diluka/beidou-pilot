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
        scene_generation = 5, operation = op, resume = job, origin = {x = 10, y = -30, hp = 100}}, 1)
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
end

-- 本轮一次交接完整后缀；回执件数仅包含本次新增的实物，不是累计数。
local function equip(game, op, first, completed)
    local manifest = ""
    for i = first, #ids do manifest = manifest .. ("%d:%d;"):format(ids[i], game.inventory.items[i - first + 2].slot) end
    assert(op.kind == "pet_wear_set" and op.item_id == ids[first] and op.slot == game.inventory.items[2].slot)
    assert(op.pet_id == snow and op.instance == 4 and op.manifest == manifest)
    for i = first, first + completed - 1 do wear(game, i) end
    return {ok = true, status = first + completed > #ids and "equipped" or "interrupted", character_id = 9,
        pet_id = snow, instance = 4, manifest = manifest, completed = completed}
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
    result = equip(game, op, 2, issue == "active" and 9 or 3)
    if issue == "changed_generation" then care.generation = care.generation + 2 end
    if issue == "wrong_pet" then result.instance = 5 end
    if issue == "moved_bag" then items[2].slot = 18 end
    if issue == "replaced" then items[#items + 1] = {inventory_type = 1, slot = 2, item_id = 1000000} end
    if issue == "stale" then care.equipment = {} end
    job, op, reason = resume(job, game, op, result)
    if op then
        assert(issue ~= "active" and job.startup.worn == 3 and job.startup.manifest == quoted)
        result = equip(game, op, 5, 6)
        if issue == "lost_gear" then care.equipment["23"] = nil end
        if issue == "moved_gear" then care.equipment["44"], care.equipment["23"] = ids[2], nil end
        if issue == "old_op" then op.item_id = ids[2] end
        job, op, reason = resume(job, game, op, result)
    end
    assert(not op and draws == before + 1)
    if reason == "ready" then assert(#items == (issue == "replaced" and 2 or 1)) end
    return reason
end

assert(run() == "ready" and run("active") == "ready" and run("changed_generation") == "ready")
assert(run("moved_gear") == "ready" and run("moved_bag") == "ready" and run("replaced") == "ready")
assert(run("oversize") == "pet_instance_unknown")
for _, issue in ipairs({"instance", "debit", "balance", "receipt", "delivery", "missing", "replay", "inactive", "stale",
    "wrong_pet", "lost_gear", "old_op", "old_generation",
    "wrong_id", "wrong_sn", "price", "zero", "malformed", "wrong_actor", "bad_serial", "truncated"}) do
    assert(run(issue) ~= "ready", issue)
end

-- 有序现物可以少于整套，仍须逐次核实原槽、已穿前缀与回执。缺件不补购。
for count = 1, 8 do
    local job, game = fresh()
    local before = draws
    delivery(game, true)
    local missing = {}
    for i = count + 2, #ids do
        game.inventory.items[i] = nil
        missing[#missing + 1] = ids[i]
    end
    for i = 1, count do
        local op = assert(startup.resume_wear(job, game))
        assert(startup.validate(job, game, op) and op.kind == "pet_wear_set")
        local manifest = ""
        for j = i, count do manifest = manifest .. ids[j + 1] .. ":" .. j .. ";" end
        assert(op.manifest == manifest and job.startup.missing == table.concat(missing, ","))
        wear(game, i + 1)
        assert(not startup.validate(job, game, op))
        local _, next_op, reason = resume(job, game, op, {ok = true, character_id = 9, instance = 4, pet_id = snow,
            status = i == count and "equipped" or "interrupted", manifest = manifest, completed = 1, set_complete = false})
        if i == count then
            assert(not next_op and reason == "equipment_partial")
        else
            assert(next_op and next_op.item_id == ids[i + 2])
        end
        job = {} -- 重新登录后从实物恢复，不能重放已确认的前缀。
    end
    local op, reason, absent = startup.resume_wear(job, game)
    assert(not op and not job.startup and reason == "equipment_partial" and absent == table.concat(missing, ","))
    assert(not startup.begin(job, game) and before == draws)
end

-- 没有装备也要明确缺件；代次缺读不否认本件已穿，也不能使旧请求再次生效。
do
    local job, game, care = fresh()
    delivery(game, true)
    game.inventory.items = {game.inventory.items[1]}
    local op, reason, absent = startup.resume_wear(job, game)
    assert(not op and reason == "equipment_partial" and absent == table.concat(ids, ",", 2))
    game.inventory.items[2] = {inventory_type = 1, slot = 2, item_id = 1812000}
    op = assert(startup.resume_wear(job, game))
    local result = {ok = true, character_id = 9, instance = 4, pet_id = snow,
        status = "equipped", manifest = op.manifest, completed = 1, set_complete = false}
    wear(game, 2)
    care.generation = nil
    local next_op
    job, next_op, reason = resume(job, game, op, result)
    assert(not next_op and reason == "wear_observed")
    care.generation = 8
    assert(not startup.step(job, game, op, result) and not startup.resume_wear(job, game))
end

-- 缺少拣取袋时翼靴、望远镜、天枰和挂件都要留在原槽；药包和配饰仍可穿。
do
    local job, game, care = fresh()
    delivery(game, true)
    table.remove(game.inventory.items, 3)
    local op = assert(startup.resume_wear(job, game))
    assert(op.manifest == "1812000:1;1812002:3;1812003:4;1802026:9;" and job.startup.missing == "1812001")
    game.inventory.items[5].slot = 18
    assert(not startup.validate(job, game, op))
    game.inventory.items[5].slot = 5
    assert(startup.validate(job, game, op))
    for _, i in ipairs({2, 4, 5}) do wear(game, i) end
    table.remove(game.inventory.items)
    care.equipment["14"] = 1802026
    local _, next_op, reason = resume(job, game, op, {ok = true, character_id = 9, instance = 4, pet_id = snow,
        status = "equipped", manifest = op.manifest, completed = 4, set_complete = false})
    assert(not next_op and reason == "equipment_partial")
    table.insert(game.inventory.items, {inventory_type = 1, slot = 2, item_id = 1812001})
    op = assert(startup.resume_wear({}, game))
    assert(op.manifest == "1812001:2;1812004:5;1812005:6;1812006:7;1812007:8;")
end

-- 宠物已出战，缺单件拣取袋。原有的翼靴要保留，回图后按新槽重新排出可穿清单。
for _, issue in ipairs({"partial", "already", "missing", "stale", "replaced", "wrong_pet", "wrong_instance",
    "inactive", "wrong_actor", "manifest", "buy", "unconfirmed"}) do
    local job, game, care = fresh()
    delivery(game, true)
    wear(game, 2)
    table.remove(game.inventory.items, 2)
    wear(game, 4)
    wear(game, 5)
    table.remove(game.inventory.items)
    care.equipment["14"] = 1802026
    local op = assert(startup.resume_wear(job, game, 1))
    assert(op.kind == "pet_fill" and op.buy == 1 and op.manifest == zero and job.startup.missing == "1812001")
    assert(startup.release(job, game, op) == op)
    local result = {ok = true, status = "filled", character_id = 9, pet_id = snow, instance = 4,
        withdrawn = 1, purchased = 0, spent = 0}
    if issue == "already" then result.withdrawn = 0
    elseif issue ~= "stale" then care.generation = care.generation + 2 end
    if issue ~= "missing" then
        game.inventory.items[2].slot = 20
        table.insert(game.inventory.items, {inventory_type = 1, slot = 12, item_id = 1812001})
    end
    if issue == "partial" then result.status = "partial" end
    if issue == "replaced" then care.pets[1].instance = "5" end
    if issue == "wrong_pet" then result.pet_id = 5000041 end
    if issue == "wrong_instance" then result.instance = 5 end
    if issue == "inactive" then care.active_count, care.pets[1].active = 0, false end
    if issue == "wrong_actor" then result.character_id = 10 end
    if issue == "manifest" then op.manifest = quoted end
    if issue == "buy" then op.buy = 0 end
    if issue == "unconfirmed" then result.ok, result.reason = false, "pet_purchase_unconfirmed" end
    local next_op, reason
    job, next_op, reason = resume(job, game, op, result)
    if issue == "partial" or issue == "already" then
        assert(next_op.kind == "pet_wear_set" and next_op.manifest == "1812001:12;1812004:20;1812005:6;1812006:7;1812007:8;")
        assert(not job.startup.fill_buy and not job.startup.missing)
    elseif issue == "missing" then
        assert(not next_op and reason == "equipment_partial" and job.startup.missing == "1812001")
    else
        assert(not next_op and reason ~= "ready" and reason ~= "equipment_partial", issue)
    end
end

-- 交出输入前现场变了：背包出现实物改为续穿，若已穿齐便在本地结束，不发旧操作。
do
    local job, game, care = fresh()
    delivery(game, true)
    for i = 2, 9 do wear(game, i) end
    local outfit = table.remove(game.inventory.items)
    local op = assert(startup.resume_wear(job, game, 0))
    assert(op.kind == "pet_fill" and op.buy == 0)
    game.inventory.items[2] = outfit
    op = assert(startup.release(job, game, op))
    assert(op.kind == "pet_wear_set" and op.manifest == "1802026:9;")
    game.inventory.items[2], care.equipment["14"] = nil, 1802026
    local next_op, reason = startup.release(job, game, op)
    assert(not next_op and reason == "ready")
end

-- 原槽可另作他用；停在非连续进度时按现有实物重新排出剩余目标。
for _, issue in ipairs({"complete", "interrupted", "not_worn"}) do
    local job, game = fresh()
    delivery(game, true)
    local op = assert(startup.resume_wear(job, game))
    local result
    if issue == "interrupted" then
        wear(game, 2)
        local hp = table.remove(game.inventory.items, 3)
        game.character.pet_care.equipment["24"] = hp.item_id
        result = {ok = true, status = "interrupted", character_id = 9, pet_id = snow, instance = 4,
            manifest = op.manifest, completed = 2}
    else
        result = equip(game, op, 2, 9)
        if issue == "not_worn" then game.character.pet_care.equipment["25"] = nil end
    end
    table.insert(game.inventory.items, {inventory_type = 1, slot = 3, item_id = 1000000})
    local _, next_op, reason = resume(job, game, op, result)
    if issue == "complete" then assert(not next_op and reason == "ready")
    elseif issue == "interrupted" then
        assert(next_op.manifest == "1812001:2;1812003:4;1812004:5;1812005:6;1812006:7;1812007:8;1802026:9;")
    else assert(not next_op and reason ~= "ready", issue) end
end

-- 背包读不到时也能核对同一原宠是否已经穿齐；宿主动作成败不替代实际穿戴。
for _, ok in ipairs({true, false}) do
    local job, game = fresh()
    delivery(game, true)
    local op = assert(startup.resume_wear(job, game, 1))
    local result = equip(game, op, 2, 9)
    if not ok then result = {ok = false, reason = "pet_wear_unconfirmed"} end
    game.inventory = nil
    local _, next_op, reason = resume(job, game, op, result)
    assert(not next_op and reason == "ready")
end

-- 本批只有磁铁。装备栏已穿时当前批次已达，后续缺口留给背包恢复后重评。
for _, worn in ipairs({true, false}) do
    local job, game = fresh()
    delivery(game, true)
    game.inventory.items = {game.inventory.items[1], game.inventory.items[2]}
    local op = assert(startup.resume_wear(job, game, 1))
    if worn then wear(game, 2) end
    game.inventory = nil
    local _, next_op, reason = resume(job, game, op, {ok = false, reason = "pet_wear_unconfirmed"})
    assert(not next_op and reason == (worn and "wear_observed" or "pet_wear_unconfirmed"))
end

-- 前置在扩容槽时不把它列为缺货，也不阻断其他实物；只有无法穿戴的留包时不进店。
do
    local job, game, care = fresh()
    delivery(game, true)
    game.inventory.items[3].slot = 25
    local op = assert(startup.resume_wear(job, game, 1))
    assert(op.manifest == "1812000:1;1812002:3;1812003:4;1802026:9;" and not job.startup.missing)
    wear(game, 2)
    for _, i in ipairs({4, 5}) do
        local row = table.remove(game.inventory.items, 3)
        care.equipment[tostring(i + 21)] = row.item_id
    end
    care.equipment["14"] = table.remove(game.inventory.items).item_id
    local _, next_op, reason = resume(job, game, op, {ok = true, character_id = 9, instance = 4, pet_id = snow,
        status = "equipped", manifest = op.manifest, completed = 4})
    assert(not next_op and reason == "equipment_partial")
    game.inventory.items[2].slot = 2
    op = assert(startup.resume_wear({}, game))
    assert(op.manifest == "1812001:2;1812004:5;1812005:6;1812006:7;1812007:8;")
end

-- 只按目前未穿的目标续接；已穿的前置不一致、同款和无关项不挡住其他目标。
for _, issue in ipairs({"start", "prefix", "complete", "gap", "absent", "duplicate", "unknown", "inactive", "extra"}) do
    local job, game, care = fresh()
    local before, items = draws, game.inventory.items
    delivery(game, issue ~= "inactive")
    local first = issue == "start" and 2 or issue == "complete" and 11 or 5
    for i = 2, first - 1 do wear(game, i) end
    if issue == "gap" then care.equipment["23"], items[3].item_id = ids[6], ids[2] end
    if issue == "absent" then items[2] = nil end
    if issue == "duplicate" then items[#items + 1] = {inventory_type = 1, slot = 18, item_id = ids[2]} end
    if issue == "unknown" then care.pets[1].item_id, items[1].item_id = 5000028, 5000028 end
    if issue == "extra" then items[#items + 1] = {inventory_type = 1, slot = 18, item_id = 1802014} end
    local op = startup.resume_wear(job, game)
    if issue == "gap" then
        assert(op.manifest == "1812000:5;1812003:4;1812005:6;1812006:7;1812007:8;1802026:9;")
    elseif issue == "prefix" or issue == "start" or issue == "extra" or issue == "duplicate" then
        assert(job.startup.resume_only and not job.startup.manifest and startup.validate(job, game, op))
        local reason
        job, op, reason = resume(job, game, op, equip(game, op, first, #ids - first + 1))
        assert(not op and reason == "ready")
    else
        assert(not op and not job.startup, issue)
    end
    assert(draws == before)
end

-- 打断后清单必须来自实际进度，不能直接相信 Python 返回的 completed。
for _, issue in ipairs({"actor", "no_actor", "instance", "id", "inactive", "swapped", "extra_pet", "unknown",
    "fault", "mismatch", "changed_manifest", "truncated", "slot", "over", "under", "zero", "short", "final",
    "negative", "fractional", "missing", "string", "changed_slot", "bag_move", "gap", "retaken", "replay"}) do
    local job, game, care = fresh()
    delivery(game, true)
    wear(game, 2)
    local op = assert(startup.resume_wear(job, game))
    local result = equip(game, op, 3, issue == "final" and 8 or 2)
    if issue == "actor" then result.character_id = 10 end
    if issue == "no_actor" then result.character_id = nil end
    if issue == "instance" then result.instance = 5 end
    if issue == "id" then result.pet_id = snow + 1 end
    if issue == "inactive" then care.pets[1].active, care.active_count = false, 0 end
    if issue == "swapped" then care.pets[1].instance = "5" end
    if issue == "extra_pet" then care.pets[2] = {item_id = snow, slot = 2, instance = "6"} end
    if issue == "unknown" then result.status = "unknown" end
    if issue == "fault" then result.ok = false end
    if issue == "mismatch" then result.manifest = op.manifest .. "x" end
    if issue == "changed_manifest" then
        op.manifest = op.manifest:gsub(":9;", ":10;")
        result.manifest = op.manifest
    end
    if issue == "truncated" then op.manifest = op.manifest:sub(1, -2); result.manifest = op.manifest end
    if issue == "slot" then op.slot = 1 end
    if issue == "over" then result.completed = 3 end
    if issue == "under" then result.completed = 1 end
    if issue == "zero" then result.completed = 0 end
    if issue == "short" then result.status = "equipped" end
    if issue == "final" then result.status = "interrupted" end
    if issue == "negative" then result.completed = -1 end
    if issue == "fractional" then result.completed = 0.5 end
    if issue == "missing" then result.completed = nil end
    if issue == "string" then result.completed = "2" end
    if issue == "changed_slot" then care.equipment["43"], care.equipment["23"] = ids[2], nil end
    if issue == "bag_move" then game.inventory.items[3].slot = 20 end
    if issue == "gap" then care.equipment["25"], game.inventory.items[2].item_id = ids[5], ids[4] end
    if issue == "retaken" then table.insert(game.inventory.items, {inventory_type = 1, item_id = 1000000, slot = 3}) end
    if issue == "replay" then
        local old = result
        job, op = resume(job, game, op, result)
        equip(game, op, 5, 2)
        result = old
    end
    local _, next_op, reason = resume(job, game, op, result)
    if issue == "final" then assert(not next_op and reason == "ready")
    elseif issue == "under" or issue == "zero" or issue == "changed_slot" or issue == "retaken" then
        assert(next_op and next_op.item_id == ids[5])
    elseif issue == "bag_move" then assert(next_op and next_op.manifest:find("1812004:20;"))
    elseif issue == "gap" then assert(next_op and next_op.item_id == ids[4])
    else assert(not next_op and reason ~= "ready", issue) end
end

-- 原槽不相邻或交错时，所有切分点仍按装备前置顺序生成精确后缀；交接前再次检查全部槽位。
for n = 0, 8 do
    local job, game = fresh()
    delivery(game, true)
    local slots = {15, 24, 8, 3, 16, 9, 12, 7, 1}
    for i, slot in ipairs(slots) do game.inventory.items[i + 1].slot = slot end
    local op = assert(startup.resume_wear(job, game))
    assert(op.manifest == "1812000:15;1812001:24;1812002:8;1812003:3;1812004:16;1812005:9;1812006:12;1812007:7;1802026:1;")
    game.inventory.items[10].slot = 6
    assert(not startup.validate(job, game, op))
    game.inventory.items[10].slot = 1
    for i = 2, n + 1 do wear(game, i) end
    job, op = resume(job, game, op, {ok = true, status = "interrupted", character_id = 9, pet_id = snow,
        instance = 4, manifest = op.manifest, completed = n})
    assert(op.kind == "pet_wear_set" and op.slot == slots[n + 1] and op.item_id == ids[n + 2])
    local suffix = ""
    for i = n + 2, #ids do suffix = suffix .. ids[i] .. ":" .. slots[i - 1] .. ";" end
    assert(op.manifest == suffix and job.startup.worn == n)
end

-- 一次零进度可恢复，前进后再次允许一次；连续两次不再发动作。
for _, stalls in ipairs({false, true}) do
    local job, game = fresh()
    local before = draws
    delivery(game, true)
    local op = assert(startup.resume_wear(job, game))
    job, op = resume(job, game, op, equip(game, op, 2, 0))
    job, op = resume(job, game, op, equip(game, op, 2, 8))
    job, op = resume(job, game, op, equip(game, op, 10, 0))
    local _, next_op, reason = resume(job, game, op, equip(game, op, 10, stalls and 0 or 1))
    assert(not next_op and reason == (stalls and "wear_interrupted" or "ready") and draws == before)
end
math.random = original_random
print(("pet startup passed: handoff max %d nodes, depth %d"):format(max_nodes, max_depth))
