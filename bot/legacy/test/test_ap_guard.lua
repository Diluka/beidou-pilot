package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
package.loaded["legacy.lib.ap_guard"] = nil
local guard = require("legacy.lib.ap_guard")

local calls, stops = 0, 0
local ctx = {state = {}, game = {player = {
    stop = function() stops = stops + 1 end,
    auto_ap = function(...)
        assert(select("#", ...) == 0, "auto_ap must use the no-argument runtime contract")
        calls = calls + 1
        return true, "auto_ap_requested"
    end,
}}}
local function character(job, ap, strength, dexterity, intelligence, luck)
    return {id = 1, job = job, ap = ap, strength = strength or 10, dexterity = dexterity or 4,
        intelligence = intelligence or 4, luck = luck or 4}
end
local world = {ready = true, now = 0, scene_generation = 1, character = character(100, 0)}
assert(not guard.wants(ctx, world))
world.character.ap = nil
assert(not guard.wants(ctx, world))
world.character.ap = 1
assert(guard.wants(ctx, world) and ctx.state.ap_guard == nil and calls == 0 and stops == 0)
ctx.state.ap_guard = {pending = {}}
assert(not guard.wants(ctx, world))
ctx.state.ap_guard = {unknown = {}}
assert(not guard.wants(ctx, world))
ctx.state.ap_guard = nil
local receipt = require("legacy.lib.growth_receipt")
local old_load = receipt.load
ctx.state.growth_receipt_path = "ignored"
receipt.load = function() return {} end
assert(not guard.wants(ctx, world))
receipt.load = old_load
ctx.state.growth_receipt_path = nil
world.character.ap = 0
local result = guard.step(ctx, world)
assert(not result.block_dynamic and calls == 0 and result.reason == "ap_empty")

world.character = character(100, 5)
result = guard.step(ctx, world)
assert(result.block_dynamic and result.action_owned and calls == 1)
world.now, world.ready, world.character = 0.1, false, nil
result = guard.step(ctx, world)
assert(result.block_dynamic and calls == 1 and result.reason == "ap_confirmation_pending",
    "temporary world loss must retain the consumed AP fence")
world.now, world.ready, world.character = 0.2, true, character(100, 5)
result = guard.step(ctx, world)
assert(result.block_dynamic and calls == 1 and result.reason == "ap_confirmation_pending")
world.now, world.character = 0.4, character(100, 3, 12, 4, 4, 4)
result = guard.step(ctx, world)
assert(result.block_dynamic and calls == 1, "partial attribute gain must not confirm all original AP")
world.now, world.character = 0.6, character(100, 3, 15, 4, 4, 4)
result = guard.step(ctx, world)
assert(not result.block_dynamic and calls == 1 and result.reason == "ap_confirmed",
    "all original AP may confirm even when a concurrent level leaves new AP")

ctx.state.ap_guard = nil
world.now, world.character = 0, character(100, 5)
guard.step(ctx, world)
world.now = 2
result = guard.step(ctx, world)
assert(not result.block_dynamic and result.status == "unknown" and calls == 2,
    "unconfirmed AP must leave a non-replayable unknown fence")
world.now, world.character = 2.2, character(100, 4, 15, 4, 4, 4)
result = guard.step(ctx, world)
assert(result.block_dynamic and calls == 3, "a later confirmed effect may clear the unknown fence")

ctx.state.ap_guard = nil
world.now, world.character = 0, character(1000, 5)
result = guard.step(ctx, world)
assert(result.reason == "job_unsupported" and calls == 3, "non-adventurer AP must never submit")
world.character = character(0, 5)
result = guard.step(ctx, world)
assert(result.reason == "job_unsupported" and calls == 3, "beginner AP must wait for first job")
world.character = character(400, 5)
result = guard.step(ctx, world)
assert(result.block_dynamic and calls == 4, "ambiguous thief SP route must not block safe AP allocation")

ctx.state.ap_guard = nil
ctx.game.player.auto_ap = nil
world.character = character(100, 4)
result = guard.step(ctx, world)
assert(not result.block_dynamic and result.reason == "auto_ap_unsupported")
print("AP guard tests passed")
