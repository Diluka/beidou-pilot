package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local scheduler = require("legacy.lib.scheduler")

local state = scheduler.new()
local sustain_calls, slow_calls = 0, 0
for tick = 0, 99 do
    local now = tick / 20
    scheduler.run(state, "sustain", now, 0.2, 0.2, function()
        sustain_calls = sustain_calls + 1
        return {status = "idle", block_dynamic = false}
    end)
    scheduler.run(state, "slow", now, 1, 0.2, function()
        slow_calls = slow_calls + 1
        return {status = "idle", block_dynamic = false}
    end)
end
assert(sustain_calls == 25, "sustain must run at 5Hz")
assert(slow_calls == 5, "AP/SP modules must run at 1Hz while idle")

state = scheduler.new()
local calls = 0
local result, called = scheduler.run(state, "transaction", 0, 1, 0.2, function()
    calls = calls + 1
    return {status = "claiming", block_dynamic = true}
end)
assert(called and result.block_dynamic)
result, called = scheduler.run(state, "transaction", 0.1, 1, 0.2, function() error("must be throttled") end)
assert(not called and result.block_dynamic and calls == 1, "cached takeover must keep blocking")
result, called = scheduler.run(state, "transaction", 0.2, 1, 0.2, function()
    calls = calls + 1
    return {status = "idle", block_dynamic = false}
end)
assert(called and not result.block_dynamic and calls == 2, "takeover confirmation must run at 0.2s")
print("scheduler tests passed")
