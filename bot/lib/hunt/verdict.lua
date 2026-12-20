-- 不把旧调度的预测附到下一轮，也不把发令当成抵达。独立保留样本内执行版本。
local M = {}

function M.capture(ctx, run, point)
    if not point.order_version then return end
    local manager = ctx.state.agent_manager
    local scheduler = manager and manager.sessions and manager.sessions["agent:scheduler"]
    if not scheduler or scheduler.stopping then return end
    local fact = ctx.shared.read("agent.hunt.verdict")
    local v = fact and fact.value
    if not v or fact.session_id ~= scheduler.session_id or v.request_id ~= run.request or not v.at
        or v.at < run.start or v.at > ctx.tick.time or ctx.tick.time - v.at >= 1.5
        or v.at <= (run.last_verdict or -1) then return end
    local order = ctx.shared.read(require("lib.agent.hunt_order").TOPIC)
    if not order or order.session_id ~= fact.session_id or order.value.goal_id ~= v.goal_id
        or order.value.scope_seq ~= v.scope_seq or order.value.version ~= point.order_version then return end
    run.last_verdict = v.at
    point.verdict = {elapsed_ms = math.floor((v.at - run.start) * 1000 + 0.5), version = v.version,
        mode = v.mode, reason = v.reason, platform = v.platform, left = v.left, covered = v.covered, remaining = v.remaining,
        support = v.support, out_ms = v.out_ms, back_ms = v.back_ms, to = v.to, to_left = v.to_left,
        new_covered = v.new_covered, new_remaining = v.new_remaining, new_support = v.new_support,
        new_out_ms = v.new_out_ms, new_back_ms = v.new_back_ms, gain_ms = v.gain_ms}
end

return M
