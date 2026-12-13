-- 原版 Skill IMG 等级样本；断言对照北斗 1.12 StatEffect 产生的自身 BuffStat。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local skills = require("lib.agent.condition_skills")

local function character(job, levels)
    local c = { job = job, hp = 100, max_hp = 100, mp = 100, skills_complete = true, skills = {} }
    for id, level in pairs(levels) do
        c.skills[tostring(id)] = { level = level }
    end
    return c
end

local function candidates(c, rows, active, inventory, hp_floor)
    local found = {}
    for _, skill in ipairs(skills.candidates(c, { skills = rows }, active or {}, inventory, hp_floor)) do
        assert(skill.kind == "skill" and type(skill.id) == "number" and not found[skill.id])
        found[skill.id] = skill
    end
    return found
end

local function check(skill, priority, effects)
    assert(skill.priority == priority)
    for stat, value in pairs(effects) do
        assert(skill.effects[stat] == value, stat)
    end
    for stat in pairs(skill.effects) do
        assert(effects[stat], stat)
    end
end

local priest = character(231, { [2001002] = 1, [2001003] = 20, [2301003] = 20, [2301004] = 1, [2311003] = 30 })
local buffs = {
    [2001002] = { { mpCon = 6, time = 111, x = 11 } },
    [2001003] = { [20] = { mpCon = 16, time = 400, pdd = 40 } },
    [2301003] = { [20] = { mpCon = 30, time = 300, x = 30 } },
    [2301004] = {
        { mpCon = 12, time = 10, pdd = 1, mdd = 1, acc = 1, eva = 1 },
        [20] = { mpCon = 24, time = 200, pdd = 20, mdd = 20, acc = 20, eva = 20 },
    },
    [2311003] = { [30] = { mpCon = 80, time = 120, x = 50 } },
}
local found = candidates(priest, buffs)
check(found[2001002], 2, { MAGIC_GUARD = 11 })
check(found[2001003], 2, { WDEF = 40 })
check(found[2301003], 2, { INVINCIBLE = 30 })
check(found[2301004], 2, { WDEF = 1, MDEF = 1, ACC = 1, AVOID = 1 })
check(found[2311003], 4, { HOLY_SYMBOL = 50 })
priest.skills["2301004"].level = 20
priest.mp = 24
found = candidates(priest, buffs)
check(found[2301004], 2, { WDEF = 20, MDEF = 20, ACC = 20, AVOID = 20 })
assert(not found[2311003] and not found[2301003])
priest.skills["2301004"].level = 0
assert(not candidates(priest, buffs)[2301004])
priest.skills["2301004"].level = 2
assert(not candidates(priest, buffs)[2301004])
assert(not next(candidates(priest, buffs, { SEAL = {} })))
assert(not next(candidates(priest, buffs, { STUN = {} })))
priest.hp = 0
assert(not next(candidates(priest, buffs)))

-- 特殊数值不能一律取 x 或按技能等级猜测。
local knight = character(132, { [1301007] = 30, [1321002] = 1, [1321000] = 30, [1005] = 1 })
found = candidates(knight, {
    [1301007] = { [30] = { mpCon = 60, time = 300, x = 60, y = 60 } },
    [1321002] = { { mpCon = 30, time = 10, x = 1, prop = 42 } },
    [1321000] = { [30] = { mpCon = 60, time = 900, x = 15 } },
    [1005] = { { mpCon = 30, time = 2400, cooltime = 300, x = 4 } },
})
check(found[1301007], 2, { HYPERBODYHP = 60, HYPERBODYMP = 60 })
check(found[1321002], 2, { STANCE = 42 })
check(found[1321000], 3, { MAPLE_WARRIOR = 15 })
check(found[1005], 4, { ECHO_OF_HERO = 4 })
assert(found[1005].cooltime == 300)
found = candidates(character(411, { [4101004] = 20, [4111001] = 1 }), {
    [4101004] = { [20] = { mpCon = 30, time = 200, speed = 40, jump = 20 } },
    [4111001] = { { mpCon = 45, time = 25, x = 103 } },
})
check(found[4101004], 3, { SPEED = 40, JUMP = 20 })
check(found[4111001], 4, { MESOUP = 103 })

-- 装备未知不影响其他增益；无形箭只认匹配弓弩，快速箭须扣血后仍严格高于安全线。
local archer = character(312, { [3101002] = 1, [3101004] = 1, [3121002] = 30, [3121008] = 30 })
local arrows = {
    [3101002] = { { hpCon = 29, mpCon = 29, time = 10, x = -2 } },
    [3101004] = { { mpCon = 15, time = 30, x = 1 } },
    [3121002] = { [30] = { mpCon = 40, time = 300, x = 15, y = 140 } },
    [3121008] = { [30] = { mpCon = 40, time = 240, cooltime = 360, pad = 26, x = 50 } },
}
found = candidates(archer, arrows)
check(found[3121002], 3, { SHARP_EYES = 3980 })
check(found[3121008], 3, { WATK = 26, CONCENTRATE = 50 })
assert(not found[3101002] and not found[3101004])
local inv = { status = "ok", checksums_valid = true, equipped = { { slot = -11, item_id = 1452051 } } }
archer.hp = 89
found = candidates(archer, arrows, nil, inv, 0.6)
check(found[3101004], 3, { SOULARROW = 1 })
assert(not found[3101002])
archer.hp = 90
assert(not candidates(archer, arrows, nil, inv)[3101002])
check(candidates(archer, arrows, nil, inv, 0.6)[3101002], 3, { BOOSTER = -2 })
inv.checksums_valid = false
assert(not candidates(archer, arrows, nil, inv, 0.6)[3101004])
inv.checksums_valid = true
inv.equipped[1].item_id = 1462000
found = candidates(archer, arrows, nil, inv, 0.6)
assert(not found[3101002] and not found[3101004])
archer.mp = 20
assert(candidates(archer, arrows, { CONCENTRATE = { value = 50 } })[3121002])

-- 魔力激化、终极无限与成本缺失。
local mage = character(212, { [2110001] = 30, [2101001] = 1, [2121004] = 1, [2121002] = 1 })
local magic = {
    [2110001] = { [30] = { x = 200, y = 140 } },
    [2101001] = { { mpCon = 10, time = 10, mad = 1 } },
    [2121004] = { { time = 11, cooltime = 600, x = 1 } },
    [2121002] = { { mpCon = 26, time = 10, x = 55, prop = 31 } },
}
mage.mp = 19
found = candidates(mage, magic)
assert(not found[2101001])
check(found[2121004], 3, { INFINITY = 1 })
mage.mp = 20
check(candidates(mage, magic)[2101001], 3, { MATK = 1 })
check(candidates(mage, magic, { INFINITY = { value = 1 } })[2121002], 3, { MANA_REFLECTION = 1 })
magic[2110001] = nil
assert(not candidates(mage, magic)[2101001])
mage.skills["2110001"] = nil
mage.skills_complete = false
assert(not candidates(mage, magic)[2101001])

-- 不因资料有攻击力或持续时间就接纳愤怒之火、龙之魂或消耗召唤石的影分身。
assert(not next(candidates(character(111, { [1101006] = 1, [1311008] = 1, [4111002] = 1 }), {
    [1101006] = { { mpCon = 12, time = 46, pad = 3, pdd = -3 } },
    [1311008] = { { mpCon = 12, time = 8, pad = 1, x = 48 } },
    [4111002] = { { mpCon = 55, time = 180, x = 80, y = 50, itemCon = 4006001, itemConNo = 1 } },
})))
local one = character(230, { [2301004] = 1 })
for _, field in ipairs({ "mpCon", "time", "pdd", "eva", "mdd", "acc" }) do
    local row = buffs[2301004][1]
    local value = row[field]
    row[field] = nil
    assert(not next(candidates(one, buffs)), field)
    row[field] = value
end
for _, field in ipairs({ "hpCon", "moneyCon", "itemCon", "itemConsume", "bulletConsume" }) do
    buffs[2301004][1][field] = 1
    assert(not next(candidates(one, buffs)), field)
    buffs[2301004][1][field] = nil
end
print("condition_skills: ok")
