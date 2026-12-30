package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local condition = require("lib.agent.condition")
local function buff(id, effects, priority, kind)
    return { id = id, kind = kind or "skill", effects = effects, priority = priority or 3 }
end
local function current(values)
    local result = {}
    for stat, value in pairs(values) do
        result[stat] = { stat = stat, value = value, remaining_ms = 1 }
    end
    return result
end
local bless = buff(2301004, { WDEF = 20, MDEF = 20, ACC = 20, AVOID = 20 }, 2)
local armor = buff(2001003, { WDEF = 40 }, 2)
local prayer = buff(2311003, { HOLY_SYMBOL = 8 }, 4)
local weak = buff(1, { WDEF = 5 }, 2, "item")
local same = buff(2, { WDEF = 40 }, 2, "item")
assert(
    not condition.choose({ bless, weak }, current({ WDEF = 40 })),
    "do not overwrite stronger defense even to gain three stats"
)
assert(condition.choose({ weak, armor, same }, {}) == armor)
assert(
    condition.choose({ armor, bless, prayer }, {}) == bless,
    "start with compatible multi-stat skill before a single upgrade"
)
assert(condition.choose({ armor, bless, prayer }, current(bless.effects)) == armor)
assert(not condition.choose({ prayer }, current({ HOLY_SYMBOL = 50 })))
assert(not condition.choose({ buff(1, { COMBO = 1 }) }, current({ COMBO = 0 })))
assert(not condition.choose({ buff(2, { SHARP_EYES = 15 << 8 | 100 }) }, current({ SHARP_EYES = 12 << 8 | 120 })))
assert(not condition.choose({ buff(2, { SHARP_EYES = 11 << 8 | 130 }) }, current({ SHARP_EYES = 12 << 8 | 120 })))
assert(condition.choose({ buff(3, { BOOSTER = -3 }) }, current({ BOOSTER = -2 })))
assert(not condition.choose({ buff(4, { BOOSTER = -1 }) }, current({ BOOSTER = -2 })))
print("condition: buff selection passed")
