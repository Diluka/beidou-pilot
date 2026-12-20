package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local verdict = require("lib.hunt.verdict")
local run = {request = "hunt", start = 2}
local scheduler = {session_id = "s"}
local value = {at = 2.5, request_id = "hunt", version = 7, goal_id = "g", remaining = 2, covered = 1,
    platform = 3, left = -12.5, reason = "redistribute", support = 0, out_ms = 4500, back_ms = 4500,
    to = 4, to_left = 220, new_remaining = 3, new_covered = 0, new_support = 1, new_out_ms = 500,
    new_back_ms = 500, gain_ms = 12000}
local order = {version = 8, goal_id = "g"}
local ctx = {tick = {time = 3}, state = {agent_manager = {sessions = {["agent:scheduler"] = scheduler}}},
    shared = {read = function(key) return {value = key == "agent.hunt.verdict" and value or order, session_id = "s"} end}}
local function observe()
    local point = {order_version = 8}
    verdict.capture(ctx, run, point)
    return point.verdict
end
for k, bad in pairs({at = 1.9, goal_id = "other", request_id = "old", scope_seq = 8}) do
    local initial = value[k]; value[k] = bad; assert(not observe()); value[k] = initial
end
scheduler.session_id = "another"; assert(not observe()); scheduler.session_id = "s"
local recorded = assert(observe())
assert(recorded.elapsed_ms == 500 and recorded.gain_ms == 12000 and not recorded.goal_id and not observe())
ctx.tick.time, value.at = 5, 3.5
assert(not observe())
print("verdict: ok")
