package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local equipment = require("lib.equipment")
local function gear(slot, tag, attack, pointer, id, dest)
    local fp = tag:rep(32)
    local e = {
        ordinary = true, instance_fingerprint = fp, body_slots = { dest or -11.0 },
        object_ref = ("eq1|test|run|123|7|1|%d|%s|%s"):format(slot, fp, pointer or tag),
        requirements_known = true, requirements = { job = 4, level = 10, strength = 0, dexterity = 0,
            intelligence = 0, luck = 0, pop = 0 },
        expiration = "150842304000000000", attack_speed = 5, remaining_upgrade_slots = 7, upgrade_count = 0,
        strength = 0, dexterity = 0, intelligence = 0, luck = 0, max_hp = 0, max_mp = 0,
        weapon_attack = attack, magic_attack = 0, weapon_defense = 0, magic_defense = 0, accuracy = 0,
        avoidability = 0, hands = 0, speed = 0, jump = 0,
    }
    return { inventory_type = 1.0, slot = slot + 0.0, quantity = 1.0, item_id = id or 1452000.0, equipment = e }
end

local function offer(id, attack, dest)
    local e = gear(1, "a", attack, nil, id, dest).equipment
    e.object_ref, e.instance_fingerprint, e.facts_complete = nil, nil, true
    return { item_id = id, equipment = e }
end

local function fixture(items, equipped)
    return { proofs = {} }, {
        world = { instance_id = "test", scene_generation = 7.0, ready = true },
        character = { status = "ok", id = 123.0, level = 30.0, job = 310.0, str = 30, dex = 50,
            int = 4, luk = 4, hp = 100, action_idle = true, attacking = false },
        inventory = { status = "ok", items = items, equipped = equipped or { gear(-11, "1", 10) },
            checksums_valid = true, unavailable = {}, capacities = { ["1"] = 24.0 } },
    }
end

do
    local weaker, equal, stronger = gear(1, "2", 9), gear(2, "3", 10), gear(3, "4", 11)
    local state, game = fixture({ weaker, equal, stronger })
    local plan = assert(equipment.inspect(state, game))
    assert(plan.candidate.object_ref == stronger.equipment.object_ref and plan.candidate.destination_slot == -11)
    assert(plan.protected == 2 and not plan.sales[2] and not plan.sales[3] and not plan.sales[1].proof)
    assert(plan.sales[1].dominator_slot == -11 and plan.sales[1].dominator_fingerprint == ("1"):rep(32))
    assert(plan.sales[1].subject_fingerprint == weaker.equipment.instance_fingerprint and plan.sales[1].quantity == 1)
    assert(not state.pending)
    -- 属性变化后重算盘点结果。
    stronger.equipment.requirements.dexterity = 60
    assert(not equipment.inspect(state, game).candidate)
    game.character.dex = 60
    assert(equipment.inspect(state, game).candidate.slot == 3)
    game.character.dex = nil
    assert(not equipment.inspect(state, game))
    game.character.dexterity = 60
    game.inventory.checksums_valid = false
    assert(not equipment.inspect(state, game))
    game.inventory.checksums_valid, game.inventory.unavailable = true, { "truncated" }
    assert(not equipment.inspect(state, game))
    game.inventory.unavailable, game.inventory.items[4] = {}, weaker
    assert(not equipment.inspect(state, game))
end

-- 职业不符是独立的清包依据，不需要伪造一件更强的身上装备。
do
    local item = gear(1, "2", 9, nil, 1382000)
    item.equipment.requirements.job = 2
    local state, game = fixture({ item }, {})
    local function inspect() return assert(equipment.inspect(state, game)) end
    local plan = inspect()
    assert(not plan.candidate and plan.sales[1].incompatible and not plan.sales[1].dominator_slot)
    for _, job in ipairs({0, 200, 999, 1300}) do
        game.character.job = job
        assert(not inspect().sales[1])
    end
    game.character.job = 310
    for _, mask in ipairs({0, 6, 32, -1}) do
        item.equipment.requirements.job = mask
        assert(not inspect().sales[1])
    end
    item.equipment.requirements.job = 2
    item.equipment.upgrade_count = 1
    assert(not inspect().sales[1])
    item.equipment.upgrade_count = 0
    state.proofs[item.equipment.instance_fingerprint] = { sold = true }
    assert(not inspect().sales[1])
end

-- 性别不合时原生可穿部位为空；只有明确排除本职业才可清包。
do
    local top = gear(1, "2", 9, nil, 1041013, -5)
    local state, game = fixture({ top }, {})
    game.character.job, game.character.level = 400, 28
    local e = top.equipment
    e.body_slots = {}
    local function inspect() return assert(equipment.inspect(state, game)) end
    local plan = inspect()
    assert(plan.sales[1].incompatible and plan.protected == 0 and not plan.candidate)
    assert(not plan.bag[1].destination_slot and not plan.bag[1].wearable)
    for _, mask in ipairs({ 0, 8, 12 }) do
        e.requirements.job = mask
        plan = inspect()
        assert(not plan.candidate and not plan.sales[1] and not plan.bag[1].wearable)
    end
    e.requirements.job = 2
    assert(inspect().sales[1].incompatible)
    e.upgrade_count = 1
    assert(not inspect().sales[1])
    e.upgrade_count = 0
    e.body_slots = nil
    assert(not inspect().sales[1])
    for _, slots in ipairs({ false, { false }, { 0 }, { -5, -6 }, { [2] = -5 }, { bad = -5 } }) do
        e.body_slots = slots
        assert(not inspect().sales[1])
    end
    e.body_slots, e.instance_fingerprint = {}, ("f"):rep(32)
    assert(not inspect().sales[1])
end

-- 已知更强或更弱都不能越过需求、比较完整性和同用途条件。
for _, mutate in ipairs({
    function(e) e.requirements.level = 31 end,
    function(e) e.requirements.job = 6; e.requirements.level = 31 end,
    function(e) e.requirements.pop = 1 end,
    function(e) e.requirements.dexterity, e.dexterity = 55, 8 end, -- 新件不能用自身加成满足派发要求。
    function(e) e.body_slots = {} end,
    function(e) e.body_slots = { -11, -10 } end,
    function(e) e.body_slots = { -11, [3] = -10 } end,
    function(e) e.remaining_upgrade_slots = nil end,
    function(e) e.requirements_known = false end,
    function(e) e.ordinary = false end,
    function(e) e.magic_defense = nil end,
    function(e) e.attack_speed = nil end,
    function(e) e.instance_fingerprint = ("f"):rep(32) end,
    function(e) e.object_ref = e.object_ref:gsub("|123|", "|124|") end,
    function(e) e.object_ref = e.object_ref:gsub("|7|", "|8|") end,
    function(_, row) row.item_id = 1462000 end,
}) do
    local bag = { gear(1, "2", 9), gear(2, "3", 11) }
    for _, row in ipairs(bag) do mutate(row.equipment, row) end
    local state, game = fixture(bag)
    local plan = assert(equipment.inspect(state, game))
    assert(not plan.candidate and plan.protected == 2 and not next(plan.sales))
end

for _, current in ipairs({1472063, 1472000}) do
    local other = current == 1472063 and 1472000 or 1472063
    local state, game = fixture({gear(1, "2", 9, nil, other), gear(2, "3", 11, nil, other)},
        {gear(-11, "1", 10, nil, current)})
    local plan = assert(equipment.inspect(state, game))
    assert(not plan.candidate and not next(plan.sales) and not equipment.purchase(plan, {offer(other, 25)}))
end

do
    local a, b, c, d, e, f = gear(1, "2", 11), gear(2, "3", 9), gear(3, "4", 11), gear(4, "5", 9),
        gear(5, "6", 11), gear(6, "7", 9)
    a.equipment.attack_speed, b.equipment.jump = 6, 3
    c.equipment.expiration, d.equipment.upgrade_count = "150842303999999999", 1
    e.equipment.remaining_upgrade_slots, f.equipment.remaining_upgrade_slots = 6, 8
    local state, game = fixture({ a, b, c, d, e, f })
    local plan = assert(equipment.inspect(state, game))
    assert(not plan.candidate and not next(plan.sales) and plan.protected == 6)
    a.equipment.weapon_attack, a.equipment.attack_speed = 10, 4
    assert(equipment.inspect(state, game).candidate.slot == 1)
    a.equipment.attack_speed = 5
    c.equipment.weapon_attack, c.equipment.expiration = 10, "0150842304000000001"
    assert(equipment.inspect(state, game).candidate.slot == 3)
    -- 旧件提供的属性在换下后会消失，不能把它计入待售项可穿时的属性。
    local old = game.inventory.equipped[1]
    old.equipment.dexterity, b.equipment.requirements.dexterity, b.equipment.jump = 10, 55, 0
    assert(not equipment.inspect(state, game).sales[2])
end

do
    local hat, pants = gear(1, "2", 1, nil, 1000000, -1), gear(2, "3", 2, nil, 1060000, -6)
    local top, suit = gear(3, "4", 5, nil, 1040000, -5), gear(-5, "5", 2, nil, 1050000, -5)
    local state, game = fixture({ hat, pants, top, gear(4, "6", 20) }, { suit })
    hat.equipment.speed = -1
    assert(not equipment.inspect(state, game).candidate, "空武器、跨套服及有负属性的空槽都不能补")
    hat.equipment.speed = 0
    assert(equipment.inspect(state, game).candidate.slot == 1)
end

do
    local state, game = fixture({})
    local a, b = offer(1452001, 11), offer(1452002, 12)
    local plan = equipment.inspect(state, game)
    local choice = assert(equipment.purchase(plan, { a, b }))
    assert(choice.item_id == 1452002 and choice.destination_slot == -11 and choice.current_fingerprint == ("1"):rep(32))
    a.equipment.jump = 3
    assert(not equipment.purchase(plan, { a, b }), "属性互有取舍不买")
    assert(not equipment.purchase(plan, { b, offer(1452003, 12) }), "相同最大项不唯一")
    assert(not equipment.purchase(plan, { offer(1000000, 2, -1) }), "不为填空槽购买")
    assert(not equipment.purchase(plan, { offer(1462000, 25) }))
    b.equipment.requirements.level = 31
    assert(not equipment.purchase(plan, { b }))
    b.equipment.requirements.level = 1
    local owned = gear(1, "3", 12)
    game.inventory.items = { owned }
    assert(not equipment.purchase(equipment.inspect(state, game), { b }))
    owned.equipment.weapon_attack = 15
    assert(not equipment.purchase(equipment.inspect(state, game), { b }))
    owned.equipment.weapon_attack, game.inventory.capacities["1"] = 10, 1
    assert(not equipment.purchase(equipment.inspect(state, game), { b }))
end
print("agent equipment planning: ok")
