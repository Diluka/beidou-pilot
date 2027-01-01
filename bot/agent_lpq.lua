-- @tick.gear 4
-- @tick.budget_instructions 10000000
local run = require("lib.lpq.run")
local protocol = require("lib.agent.protocol")

local function main(ctx)
    local lease = ctx.shared.read("agent.lpq")
    if not lease or not ctx.game.world.ready then
        ctx.game.player.stop("owned")
        return true
    end
    if lease.session_id ~= ctx.state.controller or not lease.value or lease.value.worker ~= ctx.tick.script_id then
        return "done", "lpq_cancelled"
    end
    local hold = ctx.shared.read(protocol.CONDITION_TOPIC)
    return run.step(ctx, ctx.state, lease.value, hold and hold.value == true)
end
