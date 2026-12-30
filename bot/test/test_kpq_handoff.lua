package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local handoff = require("lib.kpq.handoff")
local parse = require("lib.kpq.protocol").parse

local first, last, captain = 103000800, 103000804, 16
local function object(id, landed, x)
    return { object_id = id, item_id = 4001008, landed = landed, x = x or 508, y = 108 }
end

local function fixture(id, map, counts, bot)
    local f = { drops = 0, pickups = 0, lines = {}, tx = {}, state = {} }
    local p = {}
    function p.move(dir) f.direction = dir end
    function p.pickup(on)
        f.held = on ~= false
        if f.held then
            assert(id == captain)
            f.pickups = f.pickups + 1
        end
        return true
    end
    function p.stop(scope)
        assert(scope == "owned")
        f.stopped = true
    end
    function p.status() return { slots = { transaction = f.tx } } end
    function p.drop_item(ref, count)
        assert(id ~= captain and ref == "fresh" and math.type(count) == "integer" and count == counts[id])
        f.drops = f.drops + 1
        return true
    end
    local q = {
        leader = captain,
        is_leader = id == captain,
        bot_leader = bot or false,
        all = true,
        players = {},
        crew = { 3, 27 },
        messages = {},
        received = {},
        pickups = {},
        gathered = counts,
        passes = counts[id],
    }
    if counts[52] then q.crew[3] = 52 end
    for _, cid in ipairs({ 3, 16, 27, 52 }) do
        q.players[cid] =
            { name = "角色" .. cid, id = cid, hp = 600, x = 500, y = 120, on_ground = true, action_idle = true }
    end
    q.players[id].drop_gate_open = true
    function q.say(text) f.lines[#f.lines + 1] = text end
    local items = { { inventory_type = 2, slot = 3, item_id = 2000002, quantity = 17 } }
    if q.passes > 0 then
        items[2] = { inventory_type = 4, slot = 3, item_id = 4001008, quantity = q.passes, drop_ref = "fresh" }
    end
    local g = {
        character = q.players[id],
        player = p,
        world = { map_id = map },
        inventory = { status = "ok", checksums_valid = true, unavailable = {}, items = items },
        scene = { drops_complete = true, drops = {} },
    }
    local ctx = { tick = { time = 0, script_id = "mine" }, game = g }
    f.g, f.q = g, q
    function f.tick(dt)
        ctx.tick.time = ctx.tick.time + (dt or 0.3)
        local result, reason = handoff.step(ctx, f.state, q)
        q.messages = {}
        return result, reason
    end
    function f.send()
        assert(not f.tick() and not f.tick() and f.drops == 1)
        f.tx = { input_action = "drop_item", feedback_session_id = "mine", session_id = "mine", dispatched = true }
    end
    function f.debit()
        q.passes, items[2] = 0, nil
    end
    function f.pick(oid, who, pet)
        g.scene.drops = {}
        table.insert(
            q.pickups,
            { seq = #q.pickups + 1, object_id = oid, character_id = who or captain, pet = pet or false }
        )
    end
    return f
end

-- 玩家带队：队长在移动，前人没有确认甚至没有发言，地上还有别人的许可证。
-- 各人的集合由关卡完成，之后不追队长，也不以看见落地或拾取作为出包条件。
for _, id in ipairs({ 3, 27, 52 }) do
    local f = fixture(id, first, { [id] = 1 })
    f.q.crew = { 3, 27, 52 }
    f.q.players[captain].x, f.q.players[captain].y = 476, 110
    f.g.character.x, f.g.character.y = 546, 106
    if id ~= 3 then f.g.scene.drops = { object(101, true), object(102, false) } end
    if id == 52 then f.q.all, f.q.players[27], f.g.scene.drops_complete = false, nil, false end
    assert(not f.tick() and f.drops == 1 and not f.direction)
    f.q.players[captain].x, f.q.players[captain].y = 569, 42
    f.tx = { input_action = "drop_item", session_id = "mine", feedback_session_id = "other", dispatched = true }
    f.debit()
    assert(not f.tick() and f.drops == 1)
    f.tx.feedback_session_id = "mine"
    assert(f.tick() == "dropped" and f.tick(60) == "dropped" and f.drops == 1 and not f.held)
    assert(not next(f.q.received))
end

-- 末关各交自己的份额，等本人出包，不因其他队员、宠物或地面情况而重发。
do
    local f = fixture(27, last, { [27] = 6.0 })
    f.send()
    f.pick(101, 3, true)
    assert(not f.tick() and f.drops == 1)
    f.debit()
    assert(f.tick() == "dropped" and f.drops == 1)
    local empty = fixture(27, last, { [27] = 0 })
    assert(empty.tick() == "empty" and empty.drops == 0)
end

-- 机器人队长仍要求本人实收；未看见物品、只看见消失、旧事件均不能放行。
do
    local f = fixture(3, last, { [3] = 6.0, [27] = 0, [16] = 4 }, true)
    f.q.messages = { { id = captain, signal = parse("角色3，请把通行许可证交给我。") } }
    f.pick(80)
    f.send()
    f.debit()
    f.pick(79)
    assert(not f.tick())
    f.g.scene.drops = { object(80, true) }
    assert(not f.tick() and #f.lines == 1 and parse(f.lines[1]).object == 80)
    f.g.scene.drops = {}
    assert(not f.tick() and not f.tick() and #f.lines == 1)
    f.pick(82)
    assert(not f.tick() and f.tick(50) == "failed" and f.stopped and f.drops == 1)
end

-- 轮流运行队长与各队员的真实状态机，分别观察物品、消息和库存。
local function party(map, counts)
    local leader = fixture(captain, map, counts, true)
    local q = leader.q
    local total = counts[captain]
    for _, id in ipairs(q.crew) do
        local sender = fixture(id, map, counts, true)
        sender.q.received = q.received
        if counts[id] > 0 then
            assert(not leader.tick())
            local line = leader.lines[#leader.lines]
            assert(line:find(sender.g.character.name, 1, true))
            sender.q.messages = { { id = 27, signal = parse(line) } }
            assert(not sender.tick() and not sender.tick() and sender.drops == 0)
            sender.q.messages = { { id = captain, signal = parse(line) } }
            sender.q.gathered = { [id] = counts[id] }
            assert(not sender.tick() and sender.drops == 0)
            sender.q.gathered = counts
            sender.send()
            sender.debit()
            sender.g.scene.drops = { object(id + 90, true) }
            assert(not sender.tick() and #sender.lines == 1)
            leader.g.scene.drops = { object(id + 90, false) }
            local before = leader.pickups
            q.messages = { { id = id, signal = parse(sender.lines[1]) } }
            assert(not leader.tick() and leader.pickups == before)
            leader.g.scene.drops[1].landed = true
            assert(not leader.tick() and leader.pickups == before + 1 and leader.held)
            leader.pick(id + 90)
            sender.pick(id + 90)
            assert(sender.tick() == "delivered" and not leader.tick() and not leader.held)
            q.received[id] = true
            assert(not leader.tick() and not leader.tick() and leader.pickups == before + 1)
            total = total + counts[id]
            q.passes = total
            assert(not leader.tick())
        else
            assert(sender.tick() == "delivered" and sender.drops == 0)
        end
    end
    assert(leader.tick() == "submitted_ready" and leader.drops == 0)
end
party(first, { [3] = 1, [27] = 1, [16] = 0 })
party(first, { [3] = 1, [27] = 1, [52] = 1, [16] = 0 })
party(last, { [3] = 6, [27] = 4, [16] = 0 })
party(last, { [3] = 0, [27] = 4, [52] = 3, [16] = 3 })
party(last, { [3] = 0, [27] = 0, [16] = 10 })

local function member()
    local f = fixture(3, first, { [3] = 1, [27] = 1, [16] = 0 }, true)
    f.q.messages = { { id = captain, signal = parse("角色3，请把通行证交给我。") } }
    return f
end
do
    local f = member()
    f.send()
    assert(not f.tick() and f.drops == 1)
    f.q.passes, f.g.inventory.status = nil, "unknown"
    assert(f.tick(46) == "failed" and f.drops == 1)
    f = member()
    f.send()
    f.debit()
    f.g.scene.drops = { object(72, true) }
    assert(not f.tick())
    f.g.inventory.items[1].quantity = 16 -- 确认本人已丢出之后才喝药，不影响队长拾取。
    f.pick(72)
    assert(f.tick() == "delivered" and f.drops == 1)
end

for _, change in ipairs({
    function(f) f.q.hold = true end,
    function(f) f.q.all = false end,
    function(f) f.q.passes = nil end,
    function(f) f.g.character.on_ground = false end,
    function(f) f.g.character.drop_gate_open = false end,
    function(f) f.g.character.drop_gate_open = nil end,
    function(f) f.g.scene.drops_complete = false end,
    function(f) f.g.scene.drops = { object(12, true) } end,
    function(f) f.g.inventory.items[2].drop_ref = nil end,
    function(f) f.g.inventory.items[2].quantity = 2 end,
    function(f) f.g.inventory.items[2].item_id = 4001007 end,
    function(f) f.q.clear = true end,
    function(f) f.g.world.map_id = 103000801 end,
}) do
    local f = member()
    change(f)
    f.tick()
    f.tick()
    assert(f.drops == 0 and f.pickups == 0)
end

for _, change in ipairs({
    function(f) f.pick(22, 27) end,
    function(f) f.pick(22, captain, true) end,
    function(f) f.g.scene.drops = { object(23, true) } end,
    function(f) f.g.scene.drops = { object(22, true), object(23, true) } end,
    function(f) f.g.inventory.items[2].slot = 5 end,
    function(f)
        f.g.inventory.items[2].item_id = 4001007
        f.q.passes = 0
    end,
    function(f)
        f.g.inventory.items[1].quantity = 16
        f.debit()
    end,
}) do
    local f = member()
    f.send()
    f.g.scene.drops = { object(22, false) }
    assert(not f.tick())
    change(f)
    assert(f.tick() == "failed" and f.tick() == "failed" and f.stopped and f.drops == 1)
end

do
    local blocked = member()
    blocked.send()
    blocked.tx.dispatched, blocked.tx.effect = false, "unknown"
    assert(not blocked.tick(50) and not blocked.stopped and blocked.drops == 1)
    blocked.tx.effect, blocked.tx.reason = "rejected", "drop_gate_interrupted"
    assert(not blocked.tick() and blocked.stopped and not blocked.state.turn)
    blocked.g.character.drop_gate_open = false
    assert(not blocked.tick() and not blocked.tick() and blocked.drops == 1)
    blocked.g.character.drop_gate_open = true
    assert(not blocked.tick() and blocked.drops == 2)
    blocked.tx = { input_action = "drop_item", feedback_session_id = "mine", session_id = "mine", dispatched = true }
    blocked.debit()
    blocked.g.scene.drops = { object(33, true) }
    assert(not blocked.tick())
    blocked.pick(33)
    assert(blocked.tick() == "delivered" and blocked.drops == 2)

    local rejected = member()
    rejected.send()
    rejected.tx = { effect = "rejected", feedback_session_id = "mine", dispatched = false, reason = "busy" }
    assert(rejected.tick() == "failed" and rejected.tick() == "failed" and rejected.drops == 1)
    local f = fixture(captain, first, { [3] = 1, [27] = 1, [16] = 0 }, true)
    assert(not f.tick())
    f.g.scene.drops = { object(44, true) }
    f.q.messages = { { id = 27, signal = parse("通行证已落地，队长请捡第44号物品。") } }
    assert(not f.tick() and f.pickups == 0)
    f.q.messages = { { id = 3, signal = parse("通行证已落地，队长请捡第45号物品。") } }
    assert(f.tick() == "failed" and f.pickups == 0)
    f = fixture(captain, last, { [3] = 6, [27] = 0, [16] = 4 }, true)
    assert(not f.tick())
    f.g.scene.drops = { object(44, true) }
    f.q.messages = { { id = 3, signal = parse("通行证已落地，队长请捡第44号物品。") } }
    assert(not f.tick() and f.pickups == 1)
    f.q.passes, f.q.received[3] = 10, true
    f.pick(45)
    assert(not f.tick() and not f.tick() and f.pickups == 1)
    f.pick(44)
    assert(not f.tick() and f.tick() == "submitted_ready")
    f = fixture(captain, first, { [3] = 1, [27] = 1, [16] = 0 }, true)
    f.g.scene.drops = { object(44, true, 730) }
    assert(not f.tick())
    f.g.scene.drops[1].x = 507
    assert(f.tick() == "failed" and f.pickups == 0)
    f = fixture(captain, last, { [3] = 6, [27] = 2, [16] = 2 }, true)
    assert(not f.tick())
    f.q.passes = 10
    assert(f.tick() == "failed" and f.pickups == 0)
end
print("KPQ handoff: ok")
