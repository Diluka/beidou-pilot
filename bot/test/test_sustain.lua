package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local events = {}
package.loaded["lib.sustain"] = nil
package.loaded["lib.io"] = {event = function(_, _, data) events[#events + 1] = data.reason end}
local sustain = require("lib.sustain")
local calls = {}
local ctx = {state = {sustain = {config = {hp_item = 1, mp_item = 2}}}, game = {player = {
    use_item = function(id)
        calls[#calls + 1] = id or "clear"
        return true
    end,
    stop = function() calls[#calls + 1] = "stop" end,
    revive = function()
        calls[#calls + 1] = "revive"
        return true
    end,
}}}
local world = {now = 0, character = {hp = 50, max_hp = 100, mp = 100, max_mp = 100},
    inventory = {{item_id = 1, quantity = 1}, {item_id = 2, quantity = 1}}}
local handled, reason, action_owned = sustain.step(ctx, world)
assert(handled and action_owned and reason == "hp_potion" and calls[#calls] == 1)
world.character.hp = 65
assert(sustain.step(ctx, world))
world.character.hp = 66
assert(not sustain.step(ctx, world) and calls[#calls] == "clear")
world.character.mp = 20
handled, reason, action_owned = sustain.step(ctx, world)
assert(handled and action_owned and reason == "mp_potion" and calls[#calls] == 2)
world.character.hp = nil
handled, reason = sustain.step(ctx, world)
assert(handled and reason == "observation_unavailable" and calls[#calls] == "clear",
    "lost HP observation must withdraw only the sustained potion intent")
world.character.hp = 66
world.inventory = {{item_id = 2}, {item_id = 2, quantity = 0}}
handled, reason = sustain.step(ctx, world)
assert(not handled and reason == nil and calls[#calls] == "clear")
assert(events[#events] == "no_potion")
local no_potion_events = #events
sustain.step(ctx, world)
assert(#events == no_potion_events, "no_potion event must be rate limited")
world.now = 40
sustain.step(ctx, world)
assert(#events == no_potion_events + 1, "no_potion event must reappear after interval")
world.character.hp = 0
handled, reason, action_owned = sustain.step(ctx, world)
assert(handled and action_owned and reason == "reviving"
    and calls[#calls-1] == "stop" and calls[#calls] == "revive")
world.now = 60
handled, reason = sustain.step(ctx, world)
assert(handled and reason == "revive_unknown" and events[#events] == "revive_unknown")
local count = #calls
local event_count_before_idle = #events
sustain.step(ctx, world)
assert(#calls == count and #events == event_count_before_idle)
ctx.state.sustain = {config = {hp_item = 1, mp_item = 2}}
world.now = 20
sustain.step(ctx, world)
world.character.hp, world.character.mp = 100, 100
sustain.step(ctx, world)
assert(events[#events] == "revived")
world.character.hp = 0
count = #calls
sustain.step(ctx, world)
assert(#calls == count, "revive must not be resent after recovery")
-- HP and MP retain their hysteresis independently when priority changes.
ctx.state.sustain = {config = {hp_item = 1, mp_item = 2}}
world.inventory = {{item_id = 1, quantity = 1}, {item_id = 2, quantity = 1}}
world.character.hp, world.character.mp = 100, 20
sustain.step(ctx, world)
world.character.hp, world.character.mp = 50, 32
sustain.step(ctx, world)
assert(calls[#calls] == 1)
world.character.hp = 66
sustain.step(ctx, world)
assert(calls[#calls] == 2, "MP hysteresis must survive HP priority")
ctx.state.sustain = {config = {hp_item = 1.5, mp_item = 2}}
world.character.hp, world.character.mp = 50, 100
world.inventory = {{item_id = 1.5, quantity = 1}}
handled, reason = sustain.step(ctx, world)
assert(not handled and reason == nil)
ctx.state.sustain.config.hp_item = 2147483648
world.inventory = {{item_id = 2147483648, quantity = 1}}
handled, reason = sustain.step(ctx, world)
assert(not handled and reason == nil)
ctx.state.sustain = {revive_at = 0, revive_reported = true, config = {hp_item = 1, mp_item = 2}}
world.character.hp = 100
local event_count = #events
sustain.step(ctx, world)
assert(#events == event_count + 1 and events[#events] == "revived")
sustain.step(ctx, world)
assert(#events == event_count + 1)

ctx.state.sustain = {config = {hp_item = 1, mp_item = 2}}
world.character.hp, world.character.mp = 50, 100
world.inventory = {{item_id = 1, quantity = 1}}
ctx.game.player.use_item = function()
    calls[#calls + 1] = "potion_rejected"
    return false, "use_item_rejected"
end
handled, reason, action_owned = sustain.step(ctx, world)
assert(handled and not action_owned and reason == "use_item_rejected",
    "rejected potion requests must not claim a submitted action")
ctx.state.sustain = {config = {hp_item = 1, mp_item = 2}}
world.character.hp = 0
local revive_attempts = 0
ctx.game.player.revive = function()
    revive_attempts = revive_attempts + 1
    calls[#calls + 1] = revive_attempts == 1 and "revive_rejected" or "revive"
    if revive_attempts == 1 then return false, "revive_rejected" end
    return true
end
handled, reason, action_owned = sustain.step(ctx, world)
assert(handled and not action_owned and reason == "revive_rejected"
    and ctx.state.sustain.revive_at == nil,
    "rejected revive requests must not create a pending fence")
world.now = world.now + 0.2
handled, reason, action_owned = sustain.step(ctx, world)
assert(handled and action_owned and reason == "reviving" and revive_attempts == 2,
    "a later requestable revive must be submitted after a definite rejection")
print("sustain tests passed")
