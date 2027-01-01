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
        requirements = { job = id // 10000 == 149 and 16 or 0, level = id == 1332007 and 8 or 10,
            strength = 0, dexterity = 0,
            intelligence = 0, luck = 0, pop = 0 },
        expiration = "150842304000000000", attack_speed = 5, remaining_upgrade_slots = 7, upgrade_count = 0,
        strength = 0, dexterity = 0, intelligence = 0, luck = 0, max_hp = 0, max_mp = 0,
        weapon_attack = attack, magic_attack = 0, weapon_defense = 0, magic_defense = 0, accuracy = 0,
        avoidability = 0, hands = 0, speed = 0, jump = 0,
    }
    local category = id // 10000
    if category == 133 then
        e.action_set, e.after_image = 1, id == 1332000 and "swordOL" or "swordOS"
    elseif category == 149 and id ~= 1492024 then
        e.action_set, e.after_image = 9, "gun"
    elseif category == 137 or category == 138 then
        e.action_set, e.after_image, e.magic_attack = 6, "mace", 23
    elseif category == 132 then
        e.action_set, e.after_image = 1, "mace"
    elseif category == 130 or category == 131 then
        e.action_set, e.after_image = 1, "swordOL"
    end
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

for _, route in ipairs({
    { target = 212, jobs = { 200, 210, 211, 212 }, starter = 1372005, other = 1492000, unsupported = 1382000 },
    { target = 222, jobs = { 200, 220, 221, 222 }, starter = 1372005, other = 1492000, unsupported = 1372006 },
    { target = 232, jobs = { 200, 230, 231, 232 }, starter = 1372005, other = 1492000, unsupported = 1372006 },
    { target = 422, jobs = { 400, 420, 421, 422 }, starter = 1332007, other = 1492000, unsupported = 1332000 },
    { target = 522, jobs = { 500, 520, 521, 522 }, starter = 1492000, other = 1332007, unsupported = 1492024 },
}) do
    local owned, product = gear(route.starter, 2, 10), gear(route.starter, nil, 10)
    local target = "target_job=" .. route.target
    character.job = route.jobs[1]
    for _, values in ipairs({ "", "target_job=512", target .. "\n" .. target }) do
        configure(values)
        assert(not equipment.starter_weapon(state.root, character.job))
        assert(not inspect({ owned }).candidate and not inspect({}).starter_weapon)
    end
    configure(target)
    for _, job in ipairs({ 0, 100, 410, 412, 510, 512, 1500 }) do
        character.job = job
        assert(not equipment.starter_weapon(state.root, job))
        assert(not inspect({ owned }).candidate and not inspect({}).starter_weapon)
    end
    for _, job in ipairs(route.jobs) do
        character.job = job
        assert(equipment.starter_weapon(state.root, job) == route.starter)
        for _, id in ipairs({ 1302000, 1312004, 1322005 }) do
            local worn = { gear(id, -11, 19) }
            local plan = inspect({}, worn)
            assert(plan.starter_weapon == route.starter and not plan.weapon_in_bag)
            assert(not equipment.need(plan, { gear(route.other, nil, 30) }))
            local order = assert(equipment.need(plan, { product }))
            assert(order.item_id == route.starter and order.destination_slot == -11)
            assert(order.current_fingerprint == worn[1].equipment.instance_fingerprint)
            plan = inspect({ owned }, worn)
            assert(plan.weapon_in_bag == route.starter and not plan.starter_weapon and plan.candidate.slot == 2)
            assert(not next(plan.sales) and not equipment.need(plan, { product }))
            assert(rules.plan(state, game, owned.equipment.object_ref).candidate.slot == 2)
        end
    end
    local unsupported = gear(route.unsupported, 1, 80)
    unsupported.equipment.after_image = nil
    assert(inspect({ unsupported, owned }).weapon_in_bag == route.starter)
    assert(not inspect({ unsupported }).starter_weapon)
    local worn = { gear(route.starter, -11, 9) }
    local plan = inspect({ unsupported, gear(1322005, 2, 19) }, worn)
    assert(not plan.starter_weapon and not plan.candidate and not next(plan.sales))
    assert(not equipment.need(plan, { product, gear(route.unsupported, nil, 80) }))
    local unknown = gear(route.unsupported, -11, 80)
    unknown.equipment.action_set = nil
    assert(not next(inspect({ owned }, { unknown }).sales))
    product.equipment.after_image = nil
    assert(not equipment.need(inspect({}), { product }))
    owned.equipment.object_ref = nil
    assert(not inspect({ owned }).starter_weapon and not inspect({ owned }).candidate)
end

configure("target_job=232")
character.job = 200
local staff, wand = gear(1382000, 1, 20), gear(1372005, nil, 15)
staff.equipment.requirements.job = 2
assert(inspect({ staff }).weapon_in_bag == 1382000)
staff.equipment.requirements.intelligence = 32
assert(inspect({ staff }).starter_weapon == 1372005)
staff.equipment.requirements.intelligence, staff.equipment.magic_attack = 0, 0
assert(not inspect({ staff }).candidate)
wand.equipment.magic_attack = 0
assert(not equipment.need(inspect({}), { wand }))
wand.equipment.magic_attack, wand.equipment.action_set = 23, 1
assert(not equipment.need(inspect({}), { wand }))
configure("target_job=412")
character.job = 400
assert(inspect({ gear(1332000, 1, 80) }, { gear(1332007, -11, 10) }).candidate.slot == 1)
assert(equipment.need(inspect({}, { gear(1332000, -11, 8) }), { gear(1332007, nil, 10) }))
configure("target_job=422")
assert(inspect({ gear(1332000, 1, 27) }).weapon_in_bag == 1332000)
assert(inspect({ gear(1332005, 1, 23) }).weapon_in_bag == 1332005)
assert(inspect({ gear(1332005, 1, 23) }, { gear(1332007, -11, 10) }).candidate.slot == 1)
configure("target_job=522")
character.job = 500
local stronger = gear(1492001, 3, 14)
local plan = inspect({ gear(1002000, 1, 1, -1), gun, stronger })
assert(plan.weapon_in_bag == 1492001 and plan.candidate.slot == 3 and not equipment.need(plan, { offer }))
-- 关店后仍须穿指定的新购实例；另有更好的枪也不得替代回执。
assert(rules.plan(state, game, gun.equipment.object_ref).candidate.slot == 2)
assert(not rules.plan(state, game, gun.equipment.object_ref .. "f").candidate)
assert(inspect({ gun }, {}).weapon_in_bag == 1492000 and not inspect({}, {}).starter_weapon)
assert(not inspect({ gun }, { gear(1482000, -11, 10) }).candidate)
assert(not inspect({ gun }, { club, gear(1092000, -10, 0, -10) }).candidate)
assert(inspect({ stronger }, { gear(1492000, -11, 8) }).candidate.slot == 3)

stronger.equipment.requirements.level = 40
assert(inspect({ stronger }).starter_weapon == 1492000, "未来可穿的高级枪不能代替今天可用的短枪")
stronger.equipment.object_ref = nil
assert(not inspect({ stronger }).starter_weapon, "枪的实例不明时不再买枪")
assert(not inspect({ { inventory_type = 1, slot = 1, quantity = 1 } }).starter_weapon)
gun.equipment.requirements.dexterity = 81
assert(not inspect({ gun }).candidate and not inspect({ gun }).starter_weapon)
plan = inspect({ gear(1322006, 1, 25), gear(1322007, 2, 9) })
assert(not plan.candidate and plan.starter_weapon == 1492000 and plan.sales[2].dominator_slot == -11)
assert(not equipment.need(plan, { offer, offer }))
assert(not equipment.need(plan, { gear(1492001, nil, 50) }))
offer.equipment.requirements.dexterity = 81
assert(not equipment.need(plan, { offer }))
offer.equipment.requirements.dexterity, offer.equipment.facts_complete = 0, false
assert(not equipment.need(plan, { offer }))
offer.equipment.facts_complete = true
local hat = gear(1002001, nil, 2, -1)
plan = inspect({}, { club, gear(1002000, -1, 1, -1) })
assert(equipment.need(plan, { hat, offer }).item_id == 1492000)
assert(equipment.need(plan, { hat }).item_id == hat.item_id)
inventory.capacities["1"] = 1
assert(not equipment.need(inspect({ gear(1002000, 1, 1, -1) }), { offer }))
assert(os.remove(state.root .. "/management.state"))
print("starter weapon planning: ok")
