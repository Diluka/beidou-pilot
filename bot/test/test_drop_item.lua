-- 丢物不依赖副本、队员、地面物件或拾取回执。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local drop = require("lib.drop_item")

local function setup(id, count)
    local f = {calls = 0, releases = 0, tx = {}, op = {item_id = id, count = count}}
    local item = {item_id = id, inventory_type = id // 1000000, slot = 3, quantity = 8, drop_ref = "a"}
    local p, c = {}, {id = 15, on_ground = true, action_idle = true, drop_gate_open = true}
    local inv = {status = "ok", checksums_valid = true, unavailable = {}, items = {item}}
    local ctx = {game = {player = p, character = c, inventory = inv, world = {scene_generation = 9}},
        tick = {time = 10, script_id = "mine"}}
    function p.stop(scope) assert(scope == "owned"); f.releases = f.releases + 1 end
    function p.status() return {slots = {transaction = f.tx}} end
    function p.drop_item(ref, n)
        f.calls, f.ref = f.calls + 1, ref
        assert(n == count and math.type(n) == "integer")
        if f.blocked then return false, f.blocked end
        return true
    end
    function f.tick(dt)
        ctx.tick.time = ctx.tick.time + (dt or .1)
        return drop.step(ctx, f.op)
    end
    function f.receipt()
        f.tx = {feedback_session_id = "mine", session_id = "mine", input_action = "drop_item", dispatched = true}
    end
    f.c, f.inv, f.item, f.ctx = c, inv, item, ctx
    return f
end

local f = setup(2000002, 3.0)
f.c.drop_gate_open = false
assert(f.tick() == "pending" and f.calls == 0)
f.c.drop_gate_open, f.inv.checksums_valid = true, false
assert(f.tick() == "pending" and f.calls == 0)
f.inv.checksums_valid, f.blocked = true, "input_busy"
assert(f.tick() == "pending" and not f.op.started)
f.blocked, f.item.drop_ref = nil, "b"
assert(f.tick() == "pending" and f.ref == "b" and f.calls == 2)
f.tx = {feedback_session_id="mine", session_id="mine", input_action="drop_item", dispatched=false, effect="unknown"}
assert(f.tick(60) == "pending" and f.calls == 2)
f.receipt()
assert(f.tick() == "pending" and f.releases == 1)
f.tx = {}
assert(f.tick(60) == "pending" and f.calls == 2)
f.item.quantity = 5
assert(f.tick() == "success" and f.tick() == "success" and f.calls == 2 and f.releases == 1)

-- 背包先变不能当成功，更不能借用其他会话的回执。
f = setup(4001008, 8)
assert(f.tick() == "pending")
f.inv.items = {}
f.receipt(); f.tx.feedback_session_id = "another"
assert(f.tick() == "pending" and f.calls == 1)
f.receipt(); f.inv.unavailable = {"unread"}
assert(f.tick() == "pending")
f.inv.unavailable = {}
assert(f.tick() == "success" and f.calls == 1)

-- 只有已被清除而非仍由当前交易持有的意图才视为丢失；不推断未执行。
f = setup(4001008, 1)
assert(f.tick() == "pending")
f.tx = {feedback_session_id="mine", reason="native_input_cleared", dispatched=false}
local lost, why = f.tick()
assert(lost == "failed" and why == "drop_receipt_lost" and f.tick(80) == "failed" and f.calls == 1)

-- 只有明确未派发的暂时拒绝可以换用新观察；不可恢复的拒绝保持终态。
f = setup(4001126, 1)
assert(f.tick() == "pending")
f.tx = {feedback_session_id="mine", effect="rejected", dispatched=false, reason="drop_gate_interrupted"}
assert(f.tick(80) == "pending" and not f.op.started and f.calls == 1)
f.item.drop_ref = "fresh"
assert(f.tick() == "pending" and f.ref == "fresh" and f.calls == 2)
f.tx.reason = "drop_item_restricted_or_unknown"
local status, reason = f.tick()
assert(status == "failed" and reason == f.tx.reason)
assert(f.tick() == "failed" and f.calls == 2)

for _, invalid in ipairs({0, -1, 1.25, 9, 32768, "1"}) do
    f = setup(4001126, invalid)
    assert(f.tick() == "failed" and f.calls == 0)
end
for _, change in ipairs({
    function(t) t.ctx.game.world.scene_generation = 10 end,
    function(t) t.c.id = 16 end,
    function(t) t.ctx.tick.script_id = "another" end,
    function(t) t.item.item_id = 4001007 end,
    function(t) t.item.quantity = 5 end,
    function(t) t.item.quantity = 7; t.inv.items[2].quantity = 3 end,
}) do
    f = setup(4001126, 1)
    f.inv.items[2] = {item_id=4001126, inventory_type=4, slot=1, quantity=2, drop_ref="other"}
    assert(f.tick() == "pending" and f.ref == "a")
    f.receipt(); change(f)
    assert(f.tick() == "failed" and f.tick() == "failed" and f.calls == 1)
end
print("drop item: pending, success, failed, owner, inventory and no replay passed")
