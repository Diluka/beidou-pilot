-- 只检验穿戴与采购规划，不派发交易或模拟玩家操作。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local equipment = require("lib.equipment")
local rules = require("lib.equipment.rules")
local state = { root = "tmp/bot-test-build/gun-equipment", proofs = {} }
assert(os.execute("mkdir -p " .. state.root))
local function configure(values)
    local f = assert(io.open(state.root .. "/management.state", "w"))
    assert(f:write(values))
    assert(f:close())
end

local function gear(id, slot, attack, destination)
    local fingerprint = ("%032x"):format(id)
    local e = {
        ordinary = true, body_slots = { destination or -11 }, requirements_known = true,
        requirements = { job = id // 10000 == 149 and 16 or 0, level = 10, strength = 0, dexterity = 0,
            intelligence = 0, luck = 0, pop = 0 },
        expiration = "150842304000000000", attack_speed = 5, remaining_upgrade_slots = 7, upgrade_count = 0,
        strength = 0, dexterity = 0, intelligence = 0, luck = 0, max_hp = 0, max_mp = 0,
        weapon_attack = attack, magic_attack = 0, weapon_defense = 0, magic_defense = 0, accuracy = 0,
        avoidability = 0, hands = 0, speed = 0, jump = 0,
    }
    if slot then
        e.instance_fingerprint = fingerprint
        e.object_ref = ("eq1|test|run|123|7|1|%d|%s|%x"):format(slot, fingerprint, id)
    else
        e.facts_complete = true
    end
    return { inventory_type = 1, item_id = id, slot = slot, quantity = 1, equipment = e }
end

local character = { status = "ok", id = 123, level = 30, job = 500, str = 22, dex = 80, int = 4, luk = 4 }
local inventory = { status = "ok", checksums_valid = true, unavailable = {}, capacities = { ["1"] = 24 } }
local game = { world = { instance_id = "test", scene_generation = 7, ready = true },
    character = character, inventory = inventory }
local club, gun, offer = gear(1322005, -11, 19), gear(1492000, 2, 10), gear(1492000, nil, 10)
local function inspect(items, worn)
    inventory.items, inventory.equipped = items, worn or { club }
    return assert(equipment.inspect(state, game))
end

for _, values in ipairs({ "", "target_job=512", "target_job=522\ntarget_job=522" }) do
    configure(values)
    assert(not inspect({ gun }).candidate and not inspect({}).needs_gun)
end
configure("target_job=522")
for _, job in ipairs({ 0, 100, 510, 512, 1500 }) do
    character.job = job
    assert(not inspect({ gun }).candidate and not inspect({}).needs_gun)
end
for _, job in ipairs({ 500, 520, 521, 522 }) do
    character.job = job
    for _, id in ipairs({ 1302000, 1312004, 1322005 }) do
        local worn = { gear(id, -11, 19) }
        local plan = inspect({}, worn)
        assert(plan.needs_gun and not plan.gun_in_bag)
        local order = assert(equipment.purchase(plan, { offer }))
        assert(order.item_id == 1492000 and order.destination_slot == -11)
        assert(order.current_fingerprint == worn[1].equipment.instance_fingerprint)
        plan = inspect({ gun }, worn)
        assert(plan.gun_in_bag == 1492000 and not plan.needs_gun and plan.candidate.slot == 2)
        assert(not next(plan.sales) and not equipment.purchase(plan, { offer }))
    end
end

local stronger = gear(1492001, 3, 14)
local plan = inspect({ gear(1002000, 1, 1, -1), gun, stronger })
assert(plan.gun_in_bag == 1492001 and plan.candidate.slot == 3 and not equipment.purchase(plan, { offer }))
-- 关店后仍须穿指定的新购实例；另有更好的枪也不得替代回执。
assert(rules.plan(state, game, gun.equipment.object_ref).candidate.slot == 2)
assert(not rules.plan(state, game, gun.equipment.object_ref .. "f").candidate)
assert(inspect({ gun }, {}).gun_in_bag == 1492000 and not inspect({}, {}).needs_gun)
assert(not inspect({ gun }, { gear(1482000, -11, 10) }).candidate)
assert(not inspect({ gun }, { club, gear(1092000, -10, 0, -10) }).candidate)
plan = inspect({ gear(1322005, 1, 19) }, { gear(1492000, -11, 8) })
assert(not plan.needs_gun and not plan.candidate and not next(plan.sales) and not equipment.purchase(plan, { offer }))
assert(inspect({ stronger }, { gear(1492000, -11, 8) }).candidate.slot == 3)

stronger.equipment.requirements.level = 40
assert(inspect({ stronger }).needs_gun, "未来可穿的高级枪不能代替今天可用的短枪")
stronger.equipment.object_ref = nil
assert(not inspect({ stronger }).needs_gun, "枪的实例不明时不再买枪")
assert(not inspect({ { inventory_type = 1, slot = 1, quantity = 1 } }).needs_gun)
gun.equipment.requirements.dexterity = 81
assert(not inspect({ gun }).candidate and not inspect({ gun }).needs_gun)
plan = inspect({ gear(1322006, 1, 25), gear(1322007, 2, 9) })
assert(not plan.candidate and plan.needs_gun and plan.sales[2].dominator_slot == -11)
assert(not equipment.purchase(plan, { offer, offer }))
assert(not equipment.purchase(plan, { gear(1492001, nil, 50) }))
offer.equipment.requirements.dexterity = 81
assert(not equipment.purchase(plan, { offer }))
offer.equipment.requirements.dexterity, offer.equipment.facts_complete = 0, false
assert(not equipment.purchase(plan, { offer }))
offer.equipment.facts_complete = true
local hat = gear(1002001, nil, 2, -1)
plan = inspect({}, { club, gear(1002000, -1, 1, -1) })
assert(equipment.purchase(plan, { hat, offer }).item_id == 1492000)
assert(equipment.purchase(plan, { hat }).item_id == hat.item_id)
inventory.capacities["1"] = 1
assert(not equipment.purchase(inspect({ gear(1002000, 1, 1, -1) }), { offer }))
assert(os.remove(state.root .. "/management.state"))
print("gun equipment planning: ok")
