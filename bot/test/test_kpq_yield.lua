-- 接战成本独立于是否已获得经验。以同一路程、同一批目标比较，不依赖地图或职业。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local feedback = require("lib.combat.field_yield")
local book = {}
local function at(key, now, hp)
    return feedback.estimate(book, key, now, { travel = 5, work = 3, seconds = 2, reserve = hp or 100 })
end
local base = at("new", 0)
assert(base.visits == 0 and base.delay == 0 and base.factor == 1)
for _, case in ipairs({
    { key = "unknown" },
    { key = "empty", progress = 0 },
    { key = "slow", progress = 0.05 },
    { key = "good", progress = 5 },
    { key = "fall", lost = true, progress = 0.05 },
    { key = "long", lost = true, progress = 0.05, recovery = 7 },
    { key = "paid", lost = true, progress = 2 },
}) do
    feedback.record(book, case.key, 0, {
        travel = 5, fight = 8, loss = 30, recovery = case.recovery or 0, lost = case.lost, progress = case.progress,
    })
end
assert(at("unknown", 0).rate == base.rate and at("unknown", 0).delay == 0)
assert(at("empty", 0).rate < at("slow", 0).rate and at("slow", 0).rate < base.rate)
assert(at("good", 0).rate > base.rate and at("paid", 0).delay == 0)
assert(at("fall", 0).rate < at("slow", 0).rate and at("long", 0).rate < at("fall", 0).rate)
assert(at("long", 0).delay > at("fall", 0).delay)
assert(at("fall", 0, 5).unsafe and not at("fall", 0, 100).unsafe)
assert(at("fall", 30).delay == 0 and at("fall", 30).rate < base.rate)
assert(at("fall", 61).rate == base.rate and not at("fall", 61, 5).unsafe)
print("战场收益：缺样、低产、恢复代价、风险和历史过期通过")
