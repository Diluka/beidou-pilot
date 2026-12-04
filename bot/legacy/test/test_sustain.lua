package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local events = {}
local original_io, original_sustain = package.loaded["lib.io"], package.loaded["legacy.lib.sustain"]
package.loaded["legacy.lib.sustain"] = nil
package.loaded["lib.io"] = {event = function(_, _, data) events[#events + 1] = data.reason end}
local sustain = require("legacy.lib.sustain")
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
ctx.state.sustain = {config = {hp_item = 1, mp_item = 2}}
world.character.hp, world.character.mp = 50, 100
world.inventory = {{item_id = 1, quantity = 1}}
sustain.step(ctx, world)
assert(ctx.state.sustain.potion == "hp" and calls[#calls] == 1)
world.character.hp = 0
local count = #calls
handled, reason, action_owned = sustain.step(ctx, world)
assert(handled and not action_owned and reason == "character_dead" and #calls == count + 1
    and calls[#calls] == "clear" and ctx.state.sustain.potion == nil,
    "death must withdraw the sustained item intent before recovery")
count = #calls
sustain.step(ctx, world)
assert(#calls == count, "a cleared death intent must not continuously reoccupy the item slot")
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
package.loaded["lib.io"], package.loaded["legacy.lib.sustain"] = original_io, original_sustain
print("sustain tests passed")
