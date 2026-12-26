-- 只生成自身增益候选，不判断补放时机。映射依据北斗 1.12 StatEffect.loadFromData 和原版 Skill IMG。
-- 仅靠 time/pad 等字段无法区分增益、召唤、怪物效果和持续扣血（龙之魂）。
local M = {}
local rules = {}

local function register(priority, ids, effects, weapons)
    for _, id in ipairs(ids) do
        rules[id] = { priority = priority, effects = effects, weapons = weapons }
    end
end

-- 圣甲术 1001003 由 SkillFactory 的 action/0 = alert2 识别，和魔法铠甲同属 WDEF。
register(2, { 1001003, 11001001, 2001003, 12001002 }, { WDEF = "pdd" })
register(2, { 1301006 }, { WDEF = "pdd", MDEF = "mdd" })
for id, effects in pairs(require("lib.party_stats")) do
    register(2, { id }, effects)
end
register(2, { 2001002, 12001001 }, { MAGIC_GUARD = "x" })
register(2, { 2301003 }, { INVINCIBLE = "x" })
register(2, { 2321005 }, { HOLY_SHIELD = "x" })
register(2, { 1101007, 1201007 }, { POWERGUARD = "x" })
register(2, { 1121002, 1221002, 1321002, 21121003 }, { STANCE = "prop" })
register(2, { 21101003 }, { BODY_PRESSURE = "x" })

register(3, { 1002, 10001002, 20001002 }, { SPEED = "speed" })
register(3, { 4101004, 4201003, 14101003 }, { SPEED = "speed", JUMP = "jump" })
register(3, { 3001003, 13001002 }, { ACC = "acc", AVOID = "eva" })
register(3, { 2101001, 2201001, 12101000 }, { MATK = "mad" })
register(3, { 1111002, 11111001 }, { COMBO = 1 })
register(3, { 2121002, 2221002, 2321002 }, { MANA_REFLECTION = 1 })
register(3, { 2121004, 2221004, 2321004 }, { INFINITY = "x" })
register(3, { 3121002, 3221002 }, { SHARP_EYES = "x" })
register(3, { 3121008 }, { WATK = "pad", CONCENTRATE = "x" })
register(3, { 3221006 }, { BLIND = "x" })
register(3, { 15111006 }, { SPARK = "x" })
register(3, {
    1121000,
    1221000,
    1321000,
    2121000,
    2221000,
    2321000,
    3121000,
    3221000,
    4121000,
    4221000,
    5121000,
    5221000,
    21121000,
}, { MAPLE_WARRIOR = "x" })

-- 武器按原版 Skill/weapon、技能说明和装备栏 -11 的物品类别匹配。极速领域走特殊海盗包，不按 BOOSTER 处理。
register(3, { 3101004, 13101003 }, { SOULARROW = "x" }, { [145] = true })
register(3, { 3201004 }, { SOULARROW = "x" }, { [146] = true })
local booster = { BOOSTER = "x" }
register(3, { 1101004, 1201004, 11101001 }, booster, { [130] = true, [140] = true })
register(3, { 1101005 }, booster, { [131] = true, [141] = true })
register(3, { 1201005 }, booster, { [132] = true, [142] = true })
register(3, { 4201002 }, booster, { [133] = true })
register(3, { 1301004 }, booster, { [143] = true })
register(3, { 1301005, 21001003 }, booster, { [144] = true })
register(3, { 3101002, 13101001 }, booster, { [145] = true })
register(3, { 3201002 }, booster, { [146] = true })
register(3, { 4101003, 14101002 }, booster, { [147] = true })
register(3, { 5101006, 15101002 }, booster, { [148] = true })
register(3, { 5201003 }, booster, { [149] = true })
register(3, { 2111005, 2211005, 12101004 }, booster) -- 魔法狂暴不指定武器

register(4, { 1005, 10001005, 20001005 }, { ECHO_OF_HERO = "x" })
register(4, { 2311003 }, { HOLY_SYMBOL = "x" })
register(4, { 4111001 }, { MESOUP = "x" })
register(4, { 4211003 }, { PICKPOCKET = "x" })

local function weapon_type(inventory)
    if not inventory or inventory.status ~= "ok" or inventory.checksums_valid ~= true then return end
    local weapon
    for _, item in ipairs(inventory.equipped or {}) do
        if item.slot == -11 then
            -- 魔法手套用箭，不能按普通拳套套用快速暗器。
            if weapon or not item.item_id or item.item_id == 1472063 then return end
            weapon = item.item_id // 10000
        end
    end
    return weapon
end

-- StatEffect.calcMPChange：魔力激化对增益也生效；观察不全时不能把缺失的被动当作未学。
local amplification =
    { [211] = 2110001, [212] = 2110001, [221] = 2210001, [222] = 2210001, [1211] = 12110001, [1212] = 12110001 }
function M.mp_percent(character, skills, active)
    if active.INFINITY then return 0 end
    local id = amplification[character.job]
    if not id then return 100 end
    local passive = character.skills[tostring(id)] or character.skills[id]
    if not passive then return character.skills_complete and 100 or nil end
    if passive.level == 0 then return 100 end
    local row = skills and skills[id] and skills[id][passive.level] or passive.resource
    if row and (row.x or 0) >= 100 then return row.x end
end

function M.rule(id)
    return rules[id]
end

function M.base_mp(id, row)
    if rules[id] and rules[id].effects.INFINITY and (row.mpCon == nil or row.mpCon == 0) then return 0 end
    if row.mpCon and row.mpCon > 0 then return row.mpCon end
end

function M.stat_value(stat, field, row)
    local value = field == 1 and 1 or row[field]
    if stat == "BOOSTER" then
        if value and value < 0 then return value end -- 攻速等级越低越快。
    elseif value and value > 0 then
        if stat ~= "SHARP_EYES" then return value end
        if (row.y or 0) > 0 then return value << 8 | row.y end
    end
end

function M.mp_cost(mp, percent, active)
    if mp == 0 then return 0 end
    if not percent then return end
    mp = mp * percent // 100
    if active.CONCENTRATE then
        local reduction = active.CONCENTRATE.value
        if not reduction or reduction < 0 or reduction > 100 then return end
        mp = mp - mp * reduction // 100
    end
    return mp
end

-- 未核实的蓝耗减免不提前支用；已学激化却缺少当级倍率时不能假定只扣基础值。
function M.attack_mp(character, base)
    local active = {}
    if character.buffs_status == "ok" then
        for _, buff in ipairs(character.buffs or {}) do active[buff.stat] = buff end
    end
    return M.mp_cost(base, M.mp_percent(character, nil, active), active)
end

local function candidate(id, rule, row, character, active, percent, hp_floor)
    if
        (row.time or 0) <= 0
        or (row.cooltime or 0) < 0
        or (row.itemCon or 0) ~= 0
        or (row.itemConNo or 0) ~= 0
        or (row.itemConsume or 0) ~= 0
        or (row.moneyCon or 0) ~= 0
        or (row.bulletConsume or 0) ~= 0
    then
        return
    end

    local hp = row.hpCon or 0
    if rule.effects.BOOSTER then
        if
            hp <= 0
            or not hp_floor
            or hp_floor < 0
            or (character.max_hp or 0) <= 0
            or character.hp - hp <= character.max_hp * hp_floor
        then
            return
        end
    elseif hp ~= 0 then
        return
    end

    -- 只有终极无限的原版等级没有 mpCon，不能将其他技能的缺失成本按免费处理。
    local mp = M.base_mp(id, row)
    if not mp then return end
    mp = M.mp_cost(mp, percent, active)
    if not mp or mp > character.mp then return end

    local effects = {}
    for stat, field in pairs(rule.effects) do
        local value = M.stat_value(stat, field, row)
        if not value then return end
        effects[stat] = value
    end
    return {
        kind = "skill",
        id = id,
        mp_cost = mp,
        hp_cost = hp,
        priority = rule.priority,
        effects = effects,
        cooltime = row.cooltime or 0,
        duration = row.time,
    }
end

function M.candidates(character, catalog, active, inventory, hp_floor)
    local result = {}
    if
        not character.skills
        or not catalog
        or not catalog.skills
        or (character.hp or 0) <= 0
        or not character.mp
        or active.SEAL
        or active.STUN
        or active.MONSTER_RIDING
    then
        return result
    end
    local weapon = weapon_type(inventory)
    local percent = M.mp_percent(character, catalog.skills, active)
    for key, learned in pairs(character.skills) do
        local id = tonumber(key)
        local rule = rules[id]
        if rule and learned.level > 0 and (not rule.weapons or rule.weapons[weapon]) then
            local levels = catalog.skills[id]
            local row = levels and levels[learned.level]
            if row then
                local skill = candidate(id, rule, row, character, active, percent, hp_floor)
                if skill then result[#result + 1] = skill end
            end
        end
    end
    return result
end

return M
