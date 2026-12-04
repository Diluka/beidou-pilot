-- @tick.gear 1
-- @tick.budget_ms 100
-- @tick.overrun skip
-- Managed by the client instance; no actions are available to this observer.
local supply = require("legacy.lib.supply")

local function main(ctx)
    local world, character = ctx.game.world, ctx.game.character
    if not world.ready or not world.map_id or not world.scene_generation or not character or not character.id or character.id <= 0 then
        ctx.state.next_at = nil
        return {status = "waiting", reason = "actor_unavailable"}
    end
    local state, now = ctx.state, ctx.tick.time
    if state.next_at and now < state.next_at and state.scene == world.scene_generation and state.cid == character.id then
        return state.last
    end
    local result = supply.observe("/work/bot", character, ctx.game.inventory)
    state.next_at, state.cid, state.scene = now + 0.5, character.id, world.scene_generation
    state.last = supply.publish(ctx, world, character, result)
    return state.last
end

return {main = main, context = {}}
