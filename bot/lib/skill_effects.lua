-- 一次行动的知识，不是施放许可。范围层继续只回答攻击问题；这里补全同一行动的其他作用。
-- request.resource 必须来自该技能当前等级。基础消耗未应用角色被动、增益或减免。
local range = require("lib.skill_range")
local stats = require("lib.party_stats")
local buffs = require("lib.agent.condition_skills")
local M = {}

local limits = { [2301004] = 20, [1301007] = 30, [2311001] = 20, [2101002] = 20, [2201002] = 20, [2301001] = 20 }

local function amount(field, value)
    if type(value) == "number" and value > 0 then return { field = field, value = value } end
    return { missing = field }
end

local function party_effect(kind, geometry, evidence)
    return {
        kind = kind, origin = "caster", target = "self_and_party", target_shape = "character_point",
        geometry = geometry, evidence = evidence, status = geometry and "partial" or "unknown",
        facing = geometry and "independent" or "unknown", obstruction = geometry and "ignore_terrain" or "unknown",
        target_filter = geometry and "same_scene_non_revive_pose" or "unverified",
        missing = { geometry and "exact_point_boundaries" or "party_selection" },
    }
end

local function party_box(wide)
    local x, y = wide and 300 or 250, wide and 200 or 150
    return { kind = "rectangle", min_x = -x, min_y = -y, max_x = x, max_y = y }
end

-- V17_SKILL_RANGE_RESEARCH：减的是已选人数（含自己），不是实际加血人数。
-- 选择器先加入候选再检查上限，传入 0 时不可推断为不命中或必命中。
function M.monster_limit(action, selected)
    local count = action.count
    if not count or not count.limit then return nil, "target_limit_unknown" end
    if not count.subtract then return count.limit end
    if type(selected) ~= "number" or not math.tointeger(selected) or selected < 1 or selected > 6 then
        return nil, "recipient_count_unknown"
    end
    if selected >= count.limit then return nil, "selector_at_capacity" end
    return count.limit - selected
end

local function heal(action, damage)
    -- 选人用的是伤害缩放前的同一等级原框。复制后，两套几何可分别做空间变换。
    local raw = {}
    for k, v in pairs(damage.geometry.raw) do raw[k] = v end
    local restore = party_effect("restore_hp", raw, "heal_party_selector")
    restore.include_self = true
    restore.strength = { missing = "healing_formula" }
    damage.strength = { missing = "undead_damage_formula" }
    action.effects = { restore, damage }
    action.count = { limit = 6, subtract = "restore_hp", applies_to = "damage", includes_self = true }
    restore.count_role, damage.count_role = "selected_first", "remaining"
end

local function attributes(action, row, fields)
    local sid = action.skill_id
    for stat, field in pairs(fields) do
        -- 祝福的点选规则有独立原版证据，不向其他队伍技能外推。
        local box = sid == 2301004 and party_box(action.level > 10) or nil
        local effect = party_effect("attribute", box, "stat_effect")
        effect.stat = stat
        local value = buffs.stat_value(stat, field, row)
        local source = stat == "SHARP_EYES" and "x+y" or field == 1 and "presence" or field
        effect.strength = value and { field = source, value = value } or { missing = source }
        if sid ~= 2301004 and sid ~= 1301007 then
            -- 维护规则只证明施法者自己能取得增益，不能据此推断队友的覆盖。
            effect.target, effect.target_filter = "self", "self"
            effect.geometry, effect.missing, effect.status = { kind = "self" }, {}, "known"
        end
        effect.duration = amount("time", row.time) -- IMG 秒数，不是动作耗时
        effect.conflict = stat
        effect.count_role = "same_recipients"
        action.effects[#action.effects + 1] = effect
    end
    table.sort(action.effects, function(a, b) return a.stat < b.stat end)
end

function M.describe(request)
    local action = range.resolve(request)
    local sid = action.skill_id
    local limit = limits[sid]
    local rule = buffs.rule(sid)
    local levels = rule and request.catalog and request.catalog.skills[sid]
    local self_buff = levels and levels[request.level] and request.level > 0 and rule.effects
    if limit then
        local level = type(request.level) == "number" and math.tointeger(request.level)
        if not level or level < 1 or level > limit then
            action.reason = level == 0 and "not_learned" or "skill_level_unverified"
            return action
        end
        action.level, action.reason, action.applicability = level, nil, nil
    elseif self_buff then
        action.level, action.reason, action.applicability = request.level, nil, nil
    elseif #action.effects == 0 then
        return action
    end

    local row = sid and type(request.resource) == "table" and request.resource or {}
    local damage = action.effects[1]
    if sid == 2301002 then
        heal(action, damage)
    elseif stats[sid] or self_buff then
        attributes(action, row, stats[sid] or self_buff)
    elseif sid == 2311001 then
        -- 北斗 1.12 Skill/231 的二十档 lt/rb，奇数级上短下长一像素。
        -- StatEffect.applyBuff 按存活队员位置入框，applyTo 对接收者分别按 prop 判定。
        local x = 100 + 10 * action.level
        local box = { kind = "rectangle", min_x = -x, max_x = x, min_y = -(x * 3 // 4), max_y = (x * 3 + 3) // 4 }
        local cleanse = party_effect("cleanse", row.prop and box, "dispel")
        cleanse.strength = amount("prop", row.prop)
        cleanse.missing[#cleanse.missing + 1] = "chance_result"
        action.effects[1] = cleanse
    elseif limit then
        local distance = amount("range", row.range).value
        if sid == 2101002 and action.level == 15 and distance == nil then distance = 140 end
        action.effects[1] = {
            kind = "displacement", target = "self", target_shape = "character_point", origin = "caster",
            evidence = "teleport_range", status = "partial", target_filter = "self",
            geometry = { kind = "displacement", distance = distance }, strength = amount("range", distance),
            missing = { "valid_landing" },
        }
    else
        if not sid then
            damage.strength = { missing = "weapon_damage" }
        elseif row.mad or sid == 2001004 or sid == 2001005 then
            damage.strength = amount("mad", row.mad)
        elseif row.damage then
            damage.strength = amount("damage", row.damage)
        else
            damage.strength = { missing = "attack_coefficient" }
        end
        damage.hit_count = row.attackCount or row.bulletCount
        if sid == 5001003 then
            action.count = { limit = 1 } -- 两发命中同一目标，原版无 mobCount。
        elseif type(row.mobCount) == "number" and row.mobCount > 0 then
            action.count = { limit = row.mobCount }
        end
    end

    action.cost = {
        base_mp = buffs.base_mp(sid, row), base_hp = row.hpCon,
        action_ms = request.action_ms, ammo = row.bulletConsume or row.bulletCount,
        item = row.itemCon, quantity = row.itemConNo,
    }
    if not sid then action.cost.base_mp = 0 end
    local missing = {}
    if not action.cost.base_mp then missing[#missing + 1] = "mpCon" end
    if not action.cost.action_ms then missing[#missing + 1] = "action_ms" end
    action.cost.missing = missing
    for _, effect in ipairs(action.effects) do
        effect.source = sid or "attack"
        effect.duration = effect.duration or "instant"
        effect.conflict = effect.conflict or "none"
        effect.target_filter = effect.target_filter or "monster"
        effect.count_role = effect.count_role or "independent"
    end
    if limit or self_buff then
        action.status = action.effects[1].status
        if action.status == "unknown" then action.reason = "party_selection_unverified" end
        if action.status == "partial" then action.reason = "incomplete_effect" end
    end
    return action
end

return M
