package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local scroll = require("legacy.lib.return_scroll")

local function inventory(quantity)
    return {status = "ok", items = {{inventory_type = 2, slot = 1, item_id = 2030004, quantity = quantity}}}
end

local world = {ready = true, map_id = 100030000, scene_generation = 7}
local matched = assert(scroll.match(world, 100000000, inventory(2), 10), "exact verified tuple should match")
assert(matched.saved_maps_lower_bound >= 1, "scroll policy must save at least one map")
assert(scroll.match({ready=true, map_id=100030001, scene_generation=7}, 100000000, inventory(2), 10) == nil)
assert(scroll.match(world, 102000000, inventory(2), 10) == nil)
assert(scroll.match(world, 100000000, {status="ok", items={{inventory_type=2, item_id=2030004}}}, 10) == nil)
assert(scroll.match(world, 100000000, {status="ok", items={{inventory_type=1, item_id=2030004, quantity=2}}}, 10) == nil)

local calls = {stop = 0, request = 0}
local status = {input_action = nil, busy = false, blocked_reason = nil, dispatched = false, reason = nil}
local context = {tick = {script_id = "scroll-session"}, game = {
    character = {on_ground = true, action_idle = true},
    inventory = inventory(2),
    player = {
        stop = function() calls.stop = calls.stop + 1 end,
        status = function()
            return {busy=status.busy, blocked_reason=status.blocked_reason, held=status.held or {}, slots={
                attack=status.attack or {}, transaction={input_action=status.input_action,
                    dispatched=status.dispatched, reason=status.reason,
                    feedback_session_id=status.feedback_session_id or "scroll-session"},
            }}
        end,
        return_scroll = function(id)
            assert(id == 2030004)
            calls.request = calls.request + 1
            status = {input_action = "return_scroll", busy = false, dispatched = false, reason = "native_input_held"}
            return true
        end,
    },
}}
local state = assert(scroll.match(world, 100000000, context.game.inventory, 10))
local phase, reason = scroll.step(state, context, world, 10)
assert(phase == "running" and reason == "requested" and calls.stop == 1 and calls.request == 1)
phase = scroll.step(state, context, world, 11)
assert(phase == "running" and calls.request == 1, "waiting must not submit a second scroll")
phase = scroll.step(state, context, {ready=true, map_id=100000000, scene_generation=8}, 11.1)
assert(phase == "done", "expected target in a new scene confirms success")

local attacking = assert(scroll.match(world, 100000000, inventory(2), 12))
context.game.character.attacking = true
phase = scroll.step(attacking, context, world, 12)
assert(phase == "running" and calls.request == 1, "explicit attack state must block scroll submission")
context.game.character.attacking = nil
status = {busy=false, held={"right", "up"}}
phase = scroll.step(attacking, context, world, 12.1)
assert(phase == "running" and calls.request == 1, "both directional inputs must settle")
status = {busy=false, attack={input_action="skill"}}
phase = scroll.step(attacking, context, world, 12.2)
assert(phase == "running" and calls.request == 1, "an active attack slot cannot be hidden by scalar status")

local unknown = assert(scroll.match(world, 100000000, inventory(2), 20))
status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
scroll.step(unknown, context, world, 20)
status = {input_action="return_scroll", busy=false, dispatched=true, reason="native_dispatched"}
phase, reason = scroll.step(unknown, context, world, 25)
assert(phase == "failed" and reason == "result_unknown")

local rejected = assert(scroll.match(world, 100000000, inventory(2), 30))
status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
scroll.step(rejected, context, world, 30)
status = {input_action=nil, busy=false, dispatched=false, reason="return_scroll_not_idle"}
phase, reason = scroll.step(rejected, context, world, 30.1)
assert(phase == "fallback" and reason == "return_scroll_not_idle")
status.feedback_session_id = "other"
phase = scroll.step(rejected, context, world, 30.2)
assert(phase == "running", "another session's rejection must not stand in for our scroll result")
status.feedback_session_id = "scroll-session"
status.reason = "native_input_cleared"
phase = scroll.step(rejected, context, world, 35)
assert(phase == "failed", "a clear receipt is not proof the native call never ran")

local blocked = assert(scroll.match(world, 100000000, inventory(2), 40))
context.game.character.on_ground = false
status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
phase = scroll.step(blocked, context, world, 40)
assert(phase == "running" and calls.request == 3, "unsafe preflight must not submit")
phase, reason = scroll.step(blocked, context, world, 43)
assert(phase == "fallback" and reason == "preflight_timeout")

local wrong = assert(scroll.match(world, 100000000, inventory(2), 50))
phase, reason = scroll.step(wrong, context, {ready=true, map_id=102000000, scene_generation=8}, 50)
assert(phase == "failed" and reason == "unexpected_destination")
local same_generation = assert(scroll.match(world, 100000000, inventory(2), 51))
phase, reason = scroll.step(same_generation, context, {ready=true, map_id=100000000, scene_generation=7}, 51)
assert(phase == "failed" and reason == "unexpected_destination", "same-scene map changes cannot confirm success")

context.game.character.on_ground = true
context.game.inventory = inventory(2)
status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local inventory_unknown = assert(scroll.match(world, 100000000, context.game.inventory, 60))
scroll.step(inventory_unknown, context, world, 60)
context.game.inventory = {status="unavailable"}
status = {input_action=nil, busy=false, dispatched=false, reason="return_scroll_not_idle"}
phase = scroll.step(inventory_unknown, context, world, 60.1)
assert(phase == "running", "unknown inventory after request must not fall back to travel")
phase, reason = scroll.step(inventory_unknown, context, world, 65)
assert(phase == "failed" and reason == "result_unknown")

context.game.inventory = inventory(2)
status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local consumed = assert(scroll.match(world, 100000000, context.game.inventory, 70))
scroll.step(consumed, context, world, 70)
context.game.inventory = inventory(1)
status = {input_action=nil, busy=false, dispatched=false, reason="return_scroll_not_idle"}
phase = scroll.step(consumed, context, world, 70.1)
assert(phase == "running", "consumption evidence after request must not fall back to travel")
phase, reason = scroll.step(consumed, context, world, 75)
assert(phase == "failed" and reason == "result_unknown")

context.game.inventory = inventory(2)
status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local pending = assert(scroll.match(world, 100000000, context.game.inventory, 76))
scroll.step(pending, context, world, 76)
status = {input_action="return_scroll", busy=false, dispatched=false, reason="native_input_held"}
phase, reason = scroll.step(pending, context, world, 81)
assert(phase == "failed" and reason == "result_unknown",
    "an accepted pending request must not fall back to route travel on timeout")

local requests_before = calls.request
local preflight_unknown = assert(scroll.match(world, 100000000, inventory(2), 80))
context.game.inventory = {status="unavailable"}
status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
phase, reason = scroll.step(preflight_unknown, context, world, 80)
assert(phase == "fallback" and reason == "inventory_unavailable" and calls.request == requests_before,
    "unknown preflight inventory may fall back only before any scroll request")
local preflight_changed = assert(scroll.match(world, 100000000, inventory(2), 90))
context.game.inventory = inventory(1)
phase, reason = scroll.step(preflight_changed, context, world, 90)
assert(phase == "fallback" and reason == "inventory_changed" and calls.request == requests_before,
    "changed preflight inventory must not submit a scroll")

print("return scroll tests ok")
