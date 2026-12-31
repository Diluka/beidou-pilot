package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local explore = require("lib.combat.explore")

-- 只测同档抽样的分布和可复盘性，不复写随机数生成算法。
local roster = { 101, 72, 98, 210 }
local other = { 72, 210, 98, 101 }
assert(not explore.index(0, 101, roster, 0))
assert(explore.index(1, 101, roster, 90) == 1)
assert(explore.index(3, 101, { 98 }, 45) == 1)
assert(explore.index(3, 101, { 98, 210 }, 56) == 1)
for count = 2, 5 do
    local sampled = {}
    for turn = 1, 100 do
        local used = {}
        for _, id in ipairs(roster) do
            local n = explore.index(count, id, roster, 2026, turn)
            assert(n >= 1 and n <= count and n == explore.index(count, id, other, 2026, turn))
            used[n] = (used[n] or 0) + 1
            if id == 101 then sampled[n] = true end
        end
        for i = 1, count do
            assert((used[i] or 0) >= #roster // count and (used[i] or 0) <= math.ceil(#roster / count))
        end
    end
    for n = 1, count do assert(sampled[n], "同一角色应能探索不同的等价选择") end
end
print("同档选择：分散、复盘、换轮探索与无队回退通过")
