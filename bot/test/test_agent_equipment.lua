package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local equipment = require("lib.equipment")
local root = "tmp/bot-test-build/test-agent-equipment"
assert(os.execute("mkdir -p tmp/bot-test-build/test-agent-equipment"))
local function reset()
    os.remove(root .. "/equipment.receipt.lua")
    os.remove(root .. "/equipment-proofs.log")
end

-- 和 tick 的递归代理一样，原表只能经 __index、__len、__pairs 观察。
local function readonly(value)
    if type(value) ~= "table" then return value end
    local data = {}
    for k, v in pairs(value) do data[k] = readonly(v) end
    return setmetatable({}, {
        __index = data,
        __newindex = function() error("写入原生观察") end,
        __len = function() return #data end,
        __pairs = function() return pairs(data) end,
    })
end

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
    reset()
    local calls = { sent = 0, stopped = 0, feedback = {} }
    local game = {
        world = { instance_id = "test", scene_generation = 7.0, ready = true },
        character = { status = "ok", id = 123.0, level = 30.0, job = 310.0, str = 30, dex = 50,
            int = 4, luk = 4, hp = 100, action_idle = true, attacking = false },
        inventory = { status = "ok", items = items, equipped = equipped or { gear(-11, "1", 10) },
            checksums_valid = true, unavailable = {}, capacities = { ["1"] = 24.0 } },
        player = {
            status = function() return { slots = { transaction = calls.feedback } } end,
            stop = function(scope)
                assert(scope == "owned")
                calls.stopped = calls.stopped + 1
            end,
            equip = function(ref, slot)
                local persisted = assert(equipment.new(root).pending, "必须先持久化再派发")
                assert(persisted.object_ref == ref and persisted.destination_slot == slot)
                assert(math.type(slot) == "integer")
                calls.sent, calls.ref, calls.slot = calls.sent + 1, ref, slot
                if calls.reject then return false, "input_busy" end
                return true
            end,
        },
    }
    return equipment.new(root), { game = game, tick = { time = 0, script_id = "first" } }, calls
end

do
    local weaker, equal, stronger = gear(1, "2", 9), gear(2, "3", 10), gear(3, "4", 11)
    local state, ctx, calls = fixture({ weaker, equal, stronger })
    local game = ctx.game
    local plan = assert(equipment.inspect(state, readonly(game)))
    assert(plan.candidate.object_ref == stronger.equipment.object_ref and plan.candidate.destination_slot == -11)
    assert(plan.protected == 2 and not plan.sales[2] and not plan.sales[3] and not plan.sales[1].proof)
    assert(plan.sales[1].dominator_slot == -11 and plan.sales[1].dominator_fingerprint == ("1"):rep(32))
    assert(plan.sales[1].subject_fingerprint == weaker.equipment.instance_fingerprint and plan.sales[1].quantity == 1)
    assert(not state.pending and not equipment.new(root).pending and calls.sent == 0)
    -- 计划不会替代派发时的重新判断。属性刚刚变化后不能用旧计划换装。
    stronger.equipment.requirements.dexterity = 60
    assert(equipment.step(state, ctx) == "idle" and calls.sent == 0)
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
    local state, ctx = fixture({ item }, {})
    local function inspect() return assert(equipment.inspect(state, readonly(ctx.game))) end
    local plan = inspect()
    assert(not plan.candidate and plan.sales[1].incompatible and not plan.sales[1].dominator_slot)
    for _, job in ipairs({0, 200, 999, 1300}) do
        ctx.game.character.job = job
        assert(not inspect().sales[1])
    end
    ctx.game.character.job = 310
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

-- 已知更强或更弱都不能越过需求、比较完整性和同用途条件。
for _, mutate in ipairs({
    function(e) e.requirements.level = 31 end,
    function(e) e.requirements.job = 6; e.requirements.level = 31 end,
    function(e) e.requirements.pop = 1 end,
    function(e) e.requirements.dexterity, e.dexterity = 55, 8 end, -- 新件不能用自身加成满足派发要求。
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
    local state, ctx = fixture(bag)
    local plan = assert(equipment.inspect(state, ctx.game))
    assert(not plan.candidate and plan.protected == 2 and not next(plan.sales))
end

for _, current in ipairs({1472063, 1472000}) do
    local other = current == 1472063 and 1472000 or 1472063
    local state, ctx = fixture({gear(1, "2", 9, nil, other), gear(2, "3", 11, nil, other)},
        {gear(-11, "1", 10, nil, current)})
    local plan = assert(equipment.inspect(state, ctx.game))
    assert(not plan.candidate and not next(plan.sales) and not equipment.purchase(plan, {offer(other, 25)}))
end

do
    local a, b, c, d, e, f = gear(1, "2", 11), gear(2, "3", 9), gear(3, "4", 11), gear(4, "5", 9),
        gear(5, "6", 11), gear(6, "7", 9)
    a.equipment.attack_speed, b.equipment.jump = 6, 3
    c.equipment.expiration, d.equipment.upgrade_count = "150842303999999999", 1
    e.equipment.remaining_upgrade_slots, f.equipment.remaining_upgrade_slots = 6, 8
    local state, ctx = fixture({ a, b, c, d, e, f })
    local plan = assert(equipment.inspect(state, ctx.game))
    assert(not plan.candidate and not next(plan.sales) and plan.protected == 6)
    a.equipment.weapon_attack, a.equipment.attack_speed = 10, 4
    assert(equipment.inspect(state, ctx.game).candidate.slot == 1)
    a.equipment.attack_speed = 5
    c.equipment.weapon_attack, c.equipment.expiration = 10, "0150842304000000001"
    assert(equipment.inspect(state, ctx.game).candidate.slot == 3)
    -- 旧件提供的属性在换下后会消失，不能把它计入待售项可穿时的属性。
    local old = ctx.game.inventory.equipped[1]
    old.equipment.dexterity, b.equipment.requirements.dexterity, b.equipment.jump = 10, 55, 0
    assert(not equipment.inspect(state, ctx.game).sales[2])
end

do
    local hat, pants = gear(1, "2", 1, nil, 1000000, -1), gear(2, "3", 2, nil, 1060000, -6)
    local top, suit = gear(3, "4", 5, nil, 1040000, -5), gear(-5, "5", 2, nil, 1050000, -5)
    local state, ctx = fixture({ hat, pants, top, gear(4, "6", 20) }, { suit })
    hat.equipment.speed = -1
    assert(not equipment.inspect(state, ctx.game).candidate, "空武器、跨套服及有负属性的空槽都不能补")
    hat.equipment.speed = 0
    assert(equipment.inspect(state, ctx.game).candidate.slot == 1)
    assert(equipment.step(state, ctx, hat.equipment.object_ref) == "rejected", "指定购装也不能填空槽")
    assert(equipment.step(state, ctx) == "pending")
    ctx.game.inventory.items = { pants, top }
    ctx.game.inventory.equipped[2] = gear(-1, "2", 1, nil, 1000000, -1)
    assert(equipment.step(state, ctx) == "confirmed" and not next(state.proofs))
end

do
    local state, ctx = fixture({})
    local a, b = offer(1452001, 11), offer(1452002, 12)
    local plan = equipment.inspect(state, ctx.game)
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
    ctx.game.inventory.items = { owned }
    assert(not equipment.purchase(equipment.inspect(state, ctx.game), { b }))
    owned.equipment.weapon_attack = 15
    assert(not equipment.purchase(equipment.inspect(state, ctx.game), { b }))
    owned.equipment.weapon_attack, ctx.game.inventory.capacities["1"] = 10, 1
    assert(not equipment.purchase(equipment.inspect(state, ctx.game), { b }))
end

do
    local bought = gear(6, "a", 12, "abc")
    local duplicate = gear(2, "a", 12, "def")
    local state, ctx, calls = fixture({ bought, duplicate })
    local game = ctx.game
    local original = gear(5, "a", 12, "abc").equipment.object_ref
    assert(equipment.step(state, ctx, original:gsub("run", "other")) == "rejected")
    assert(equipment.step(state, ctx, original:gsub("|7|", "|8|")) == "rejected")
    assert(equipment.step(state, ctx, original:gsub("abc$", "ab1")) == "rejected")
    assert(calls.sent == 0)
    ctx.game = readonly(game)
    assert(equipment.step(state, ctx, original) == "pending" and state.pending)
    assert(calls.ref == bought.equipment.object_ref and calls.slot == -11)
    local receipt = require("lib.profession.growth_receipt")
    local sent = assert(receipt.load(state.path))
    ctx.game = game
    assert(not equipment.inspect(state, game))
    calls.feedback = { feedback_session_id = "first", dispatched = true, effect = "unknown" }
    game.inventory.equipped = { gear(-11, "a", 12, "def") }
    game.inventory.items = { gear(6, "1", 10), gear(4, "1", 10, "f") }
    assert(equipment.step(state, ctx) == "pending", "同内容另一个对象不能确认")
    game.inventory.equipped = { gear(-11, "a", 12, "abc") }
    game.inventory.items[1] = bought
    assert(equipment.step(state, ctx) == "pending", "原引用仍然在源槽")
    game.inventory.items[1] = gear(6, "1", 10)
    assert(equipment.step(state, ctx) == "confirmed" and not state.pending)
    assert(calls.sent == 1 and calls.stopped == 1)
    -- 商店交接会重建 Lua 主控；已确认的证明及其消费记录必须跨会话保留。
    state = equipment.new(root)
    local plan = equipment.inspect(state, game)
    local id = assert(plan.sales[4].proof)
    assert(not plan.sales[6] and plan.protected == 1)
    -- 模拟证明已写、换装收据还没删时中断。续启时不能多生成或重发一份。
    assert(receipt.record(state.path, sent))
    state = equipment.new(root)
    assert(equipment.step(state, ctx) == "confirmed" and calls.sent == 1)
    assert(equipment.inspect(state, game).sales[4].proof == id)
    game.inventory.equipped = { gear(-11, "b", 14) }
    assert(not next(equipment.inspect(state, game).sales), "身上支配实例变更，不能套用旧证明")
    game.inventory.equipped = { gear(-11, "a", 12, "abc") }
    assert(not equipment.sold(state, id .. "0"))
    assert(equipment.sold(state, id))
    game.inventory.items[2] = nil
    state = equipment.new(root)
    assert(not equipment.sold(state, id) and not next(equipment.inspect(state, game).sales))
end

do
    local state, ctx, calls = fixture({ gear(1, "2", 12) })
    local c = ctx.game.character
    c.attacking = true
    assert(equipment.step(state, ctx) == "idle")
    c.attacking, c.action_idle = false, false
    assert(equipment.step(state, ctx) == "idle")
    c.action_idle, ctx.game.shop = true, {open = true}
    assert(equipment.step(state, ctx) == "idle" and calls.sent == 0)
    ctx.game.shop.open = false
    assert(equipment.step(state, ctx) == "pending")
    ctx.game.inventory.items, ctx.game.inventory.equipped = { gear(1, "1", 10) }, { gear(-11, "2", 12) }
    ctx.game.world.scene_generation = 8
    for _, row in ipairs({ ctx.game.inventory.items[1], ctx.game.inventory.equipped[1] }) do
        row.equipment.object_ref = row.equipment.object_ref:gsub("|7|", "|8|")
    end
    assert(equipment.step(state, ctx) == "unknown" and not next(state.proofs))
    assert(equipment.step(equipment.new(root), ctx) == "unknown" and calls.sent == 1)
end

do
    local state, ctx, calls = fixture({ gear(1, "2", 12) })
    assert(equipment.step(state, ctx) == "pending")
    ctx.game.inventory.checksums_valid, ctx.tick.time = false, 2
    assert(equipment.step(state, ctx) == "unknown" and not state.pending and state.unknown)
    ctx.game.inventory.checksums_valid = true
    assert(equipment.step(state, ctx) == "unknown")
    state = equipment.new(root)
    assert(state.pending and equipment.step(state, ctx) == "unknown" and calls.sent == 1)
    ctx.game.inventory.items, ctx.game.inventory.equipped = { gear(1, "1", 10) }, { gear(-11, "2", 12) }
    assert(equipment.step(state, ctx) == "confirmed" and calls.sent == 1)
    assert(equipment.inspect(equipment.new(root), ctx.game).sales[1].proof)
end

do
    local state, ctx, calls = fixture({ gear(1, "2", 12) })
    ctx.game.inventory.equipped[1].equipment.upgrade_count = 1
    assert(equipment.step(state, ctx) == "pending")
    local old = gear(1, "1", 10)
    old.equipment.upgrade_count = 1
    ctx.game.inventory.items, ctx.game.inventory.equipped = { old }, { gear(-11, "2", 12) }
    assert(equipment.step(state, ctx) == "confirmed" and calls.sent == 1)
    assert(not next(state.proofs) and not next(equipment.inspect(state, ctx.game).sales))
end

do
    local state, ctx, calls = fixture({ gear(1, "2", 12) })
    local missing = equipment.new(root .. "/absent")
    assert(equipment.step(missing, ctx) == "rejected" and calls.sent == 0)
    calls.reject = true
    assert(equipment.step(state, ctx) == "rejected" and not equipment.new(root).pending)
    calls.reject = false
    assert(equipment.step(state, ctx) == "pending")
    calls.feedback = { feedback_session_id = "other", effect = "rejected", dispatched = false }
    assert(equipment.step(state, ctx) == "pending")
    calls.feedback.feedback_session_id = "first"
    assert(equipment.step(state, ctx) == "rejected" and not equipment.new(root).pending)
    assert(calls.sent == 2 and calls.stopped == 1)
    local broken = assert(io.open(root .. "/equipment-proofs.log", "wb"))
    assert(broken:write("sold 1-"))
    assert(broken:close())
    state = equipment.new(root)
    assert(not equipment.inspect(state, ctx.game) and equipment.step(state, ctx) == "unknown" and calls.sent == 2)
end

reset()
print("agent equipment: ok")
