-- @tick.gear 4
-- @tick.budget_instructions 10000000
-- 本次副本的移动、战斗、拾取和窗口事务共用一个执行者，主控仍负责聊天、自保和取消。
local run = require("lib.kpq.run")
local protocol = require("lib.agent.protocol")

local function main(ctx)
    local s = ctx.state
    local lease = ctx.shared.read("agent.kpq")
    if not lease or not ctx.game.world.ready then
        ctx.game.player.stop("owned")
        return true, s.last_progress
    end
    if lease.session_id ~= s.controller or not lease.value or lease.value.worker ~= ctx.tick.script_id then
        return "done", "kpq_cancelled"
    end
    local hold = ctx.shared.read(protocol.CONDITION_TOPIC)
    local status, value = run.step(ctx, s, lease.value, hold and hold.value == true)
    if status == true then s.last_progress = value end
    return status, value
end
