-- Read-only V17 attack evidence. See docs/V17_SKILL_RANGE_RESEARCH.md.
local skill_ids = require("lib.v17_skill_ids")
local M = {}

-- 仅记录原版已核验的分派路径。菜单与攻击查询共用；召唤、混合效果不进入普通攻击槽。
local area_spell = {branch = "spell_box", limit = 30, area = true}
local arrow_skill = {branch = "arrow", limit = 20}
local direct = {
    [1001004] = {branch = "swing", limit = 20},
    [1001005] = {branch = "swing", limit = 20, area = true},
    [1311001] = {branch = "weapon_box", weapon = "spear", limit = 30, by_count = true},
    [2001004] = {branch = "spell", limit = 20, projectile = true},
    [2001005] = {branch = "spell", limit = 20},
    [2201004] = {branch = "spell", limit = 30},
    [2301005] = {branch = "spell", limit = 30, projectile = true},
    [2111002] = area_spell, [2201005] = area_spell, [2211002] = area_spell, [2321008] = area_spell,
    [3001004] = arrow_skill, [3001005] = arrow_skill,
    [3111006] = {branch = "bow", limit = 30},
    [4001344] = {branch = "claw", limit = 20},
    [5001003] = {branch = "gun", limit = 20},
}
local limits = {[2121005] = 30, [2301002] = 30, [3121006] = 30, [3221005] = 30}

function M.slot(id, row)
    local rule = direct[id]
    if not rule then return end
    if rule.by_count and (not row or not row.mobCount or row.mobCount < 1) then return nil, "skill_resource_unavailable" end
    return (rule.area or rule.by_count and row.mobCount > 1) and "area" or "single"
end

local passive_bonus = {[3000002] = 15, [13000001] = 15, [4000001] = 25, [14000001] = 25}
local adventurer_jobs = {
    [0] = true, [100] = true, [110] = true, [111] = true, [112] = true,
    [120] = true, [121] = true, [122] = true, [130] = true, [131] = true, [132] = true,
    [200] = true, [210] = true, [211] = true, [212] = true, [220] = true, [221] = true, [222] = true,
    [230] = true, [231] = true, [232] = true, [300] = true, [310] = true, [311] = true, [312] = true,
    [320] = true, [321] = true, [322] = true, [400] = true, [410] = true, [411] = true, [412] = true,
    [420] = true, [421] = true, [422] = true, [500] = true, [510] = true, [511] = true, [512] = true,
    [520] = true, [521] = true, [522] = true,
}
local cygnus_jobs = {
    [1000] = true, [1100] = true, [1110] = true, [1111] = true, [1112] = true,
    [1200] = true, [1210] = true, [1211] = true, [1212] = true, [1300] = true, [1310] = true,
    [1311] = true, [1312] = true, [1400] = true, [1410] = true, [1411] = true, [1412] = true,
    [1500] = true, [1510] = true, [1511] = true, [1512] = true,
}
-- Exact level groups in the V17 resource; do not extrapolate another client's level data.
local explosion_boxes = {
    {110, -82, 83}, {120, -90, 90}, {130, -97, 98}, {140, -105, 105}, {150, -112, 113},
    {160, -120, 120}, {170, -127, 128}, {180, -135, 135}, {190, -142, 143}, {200, -150, 150},
}
local non_attack = {
    [2001002] = "buff", [1301007] = "buff", [2301004] = "buff", [2101002] = "displacement",
}
local weapon_types = {
    [130] = "sword", [131] = "axe", [132] = "blunt", [133] = "dagger", [137] = "wand", [138] = "staff",
    [140] = "sword", [141] = "axe", [142] = "blunt", [143] = "spear", [144] = "polearm",
    [145] = "bow", [146] = "crossbow", [147] = "claw", [148] = "knuckle", [149] = "gun",
}
local melee_weapons = {
    unarmed = true, sword = true, axe = true, blunt = true, dagger = true, wand = true, staff = true,
    spear = true, polearm = true, knuckle = true,
}
local arrow = {base = 300, adventurer = 3000002, cygnus = 13000001}
local projectile = {
    bow = arrow, crossbow = arrow,
    claw = {base = 200, adventurer = 4000001, cygnus = 14000001}, gun = {base = 200},
}

local function weapon_class(value)
    if type(value) == "number" then
        local item = math.tointeger(value)
        if item == 0 then return "unarmed" end
        return item and weapon_types[item // 10000] or nil
    end
    if type(value) == "string" and (melee_weapons[value] or projectile[value]) then return value end
    return nil
end

local function band(near_x, far_x)
    return {
        kind = "forward_bands", near_x = near_x, far_x = far_x, band_width = 20,
        center_y = -28, half_height = {distance = "band_near_edge", divisor = 4, rounding = "floor"},
    }
end

local function box(xmin, ymin, xmax, ymax)
    return {kind = "rectangle", min_x = xmin, min_y = ymin, max_x = xmax, max_y = ymax}
end

-- 只对明确使用等级矩形的分支做变换。带原框时绝不按等级表覆盖读数；
-- 旧版离线查询和旧桥没有向量，仅保留过去已核对的三个兼容结果。
local function level_box(sid, level, row, directional)
    local lt, rb = row.lt, row.rb
    if lt or rb then
        if not lt or not rb or lt.x >= rb.x or lt.y >= rb.y then return end
        -- 原框向左，求交器以向右为正。保留上下边界不对称。
        if directional then return box(-rb.x, lt.y, -lt.x, rb.y) end
        if lt.x == -rb.x then return box(lt.x, lt.y, rb.x, rb.y) end
    elseif sid == 2111002 then
        local old = explosion_boxes[(level - 1) // 3 + 1]
        return box(-old[1], old[2], old[1], old[3])
    elseif sid == 2321008 then
        return box(-400, -350, 400, 250)
    elseif sid == 2301002 then
        return level <= 15 and box(-250, -150, 250, 150) or box(-300, -200, 300, 200)
    end
end

local function attack_effect(source, origin, facing, obstruction, geometry, missing)
    return {
        kind = "damage", target = "monster", target_shape = "monster_rect", origin = origin,
        facing = facing, obstruction = obstruction, geometry = geometry, evidence = source, missing = missing,
        status = #missing == 0 and "known" or "partial",
    }
end

local function physical_range(request, weapon, job)
    local rule = projectile[weapon]
    local far_x, missing = nil, {"near_x", "ranged_branch_selection"}
    local modifier = {kind = "weapon_base", base_far_x = rule.base, weapon = weapon}
    if request.action == "skill" and weapon == "gun" then
        far_x = request.resource.range
        modifier.kind, modifier.skill_id, modifier.level = "skill_range", request.skill_id, request.level
    elseif not rule.adventurer then
        far_x = rule.base
    else
        local passive_id = adventurer_jobs[job] and rule.adventurer or cygnus_jobs[job] and rule.cygnus
        if passive_id then
            modifier.kind, modifier.skill_id = "passive_range", passive_id
            modifier.per_level = passive_bonus[passive_id]
            local passives = request.passives
            local entry, passive_level
            if type(passives) == "table" then
                entry = passives[passive_id]
                if entry == nil then entry = passives[tostring(passive_id)] end
                if entry == nil and request.passives_complete == true then
                    passive_level = 0
                else
                    local value = type(entry) == "table" and entry.level or entry
                    passive_level = type(value) == "number" and math.tointeger(value) or nil
                end
            end
            if passive_level and passive_level >= 0 and passive_level <= 8 then
                modifier.level = passive_level
                modifier.bonus_x = passive_level * modifier.per_level
                far_x = rule.base + modifier.bonus_x
            else
                missing[#missing + 1] = "passive_level"
            end
        else
            missing[#missing + 1] = "job"
        end
    end
    local effect = attack_effect("physical_projectile", "caster", "forward", "directed_terrain",
        band(nil, far_x), missing)
    effect.modifiers = {modifier}
    return effect
end

local warrior_weapon = {sword = true, axe = true, blunt = true, spear = true, polearm = true}
local function melee_range()
    return attack_effect("melee_action_rectangle", "caster", "mirror_x", "unknown",
        {kind = "action_rectangle"}, {"action_rectangle_coordinates", "obstruction"})
end

function M.resolve(request)
    local out = {version = "V17", status = "unknown", effects = {}}
    if type(request) ~= "table" or (request.action ~= "attack" and request.action ~= "skill") then
        out.reason = "invalid_action"
        return out
    end
    out.action = request.action
    local weapon = weapon_class(request.weapon)
    local job = type(request.job) == "number" and math.tointeger(request.job) or nil
    if request.action == "attack" then
        if projectile[weapon] then
            out.effects[1] = physical_range(request, weapon, job)
        elseif melee_weapons[weapon] then
            out.effects[1] = melee_range()
        else
            out.reason = "weapon_unknown"
            return out
        end
    else
        local sid = math.tointeger(request.skill_id)
        out.skill_id = sid
        if not sid or sid < 1 then
            out.reason = "invalid_skill_id"
            return out
        end
        if not skill_ids[sid] then
            out.reason = "unrecognized_skill_id"
            return out
        end
        if passive_bonus[sid] or non_attack[sid] then
            out.applicability, out.reason = "not_applicable", "not_an_attack"
            out.classification = non_attack[sid] or "passive"
            if passive_bonus[sid] then
                out.modifier = {kind = "passive_range", per_level = passive_bonus[sid], max_known_level = 8}
            end
            return out
        end
        local rule = direct[sid]
        local limit = rule and rule.limit or limits[sid]
        if not limit then
            out.reason = "insufficient_evidence"
            return out
        end
        local level = type(request.level) == "number" and math.tointeger(request.level) or nil
        if level == 0 then
            out.applicability, out.reason = "not_applicable", "not_learned"
            return out
        elseif not level or level < 1 or level > limit then
            out.reason = "skill_level_unverified"
            return out
        end
        out.level = level
        local branch = rule and rule.branch
        if branch == "spell" then
            out.effects[1] = attack_effect("magic_single_target", "caster", "forward",
                rule.projectile and "directed_terrain" or "ignore_terrain", band(50, 300), {})
            out.effects[1].branch = "ordinary_cast"
        elseif branch == "weapon_box" or branch == "spell_box" or sid == 2301002 then
            if rule and rule.weapon and weapon ~= rule.weapon then
                out.reason = weapon and "weapon_mismatch" or "weapon_unknown"
                if weapon then out.applicability = "not_applicable" end
                return out
            end
            local row = request.resource or {}
            local geometry = level_box(sid, level, row, branch == "weapon_box")
            if not geometry then
                out.reason = "skill_resource_unavailable"
                return out
            end
            if branch == "weapon_box" then
                out.effects[1] = attack_effect("melee_skill_rectangle", "caster", "mirror_x", "ignore_terrain", geometry, {})
                out.effects[1].multiple_targets = (row.mobCount or 0) > 1
            else
                if sid == 2301002 then
                    geometry = {kind = "scaled_rectangle", raw = geometry, factor = 0.6, rounding = "toward_zero"}
                end
                out.effects[1] = attack_effect("magic_area_rectangle", "caster", "independent", "ignore_terrain",
                    geometry, sid == 2301002 and {"exact_scaled_boundaries"} or {})
                out.effects[1].branch = "ordinary_cast"
                if sid == 2301002 then out.effects[1].target_filter = "undead" end
            end
        elseif branch == "swing" then
            if not warrior_weapon[weapon] then
                out.reason = weapon and "weapon_mismatch" or "weapon_unknown"
                if weapon then out.applicability = "not_applicable" end
                return out
            end
            out.effects[1] = melee_range()
            if rule.area then out.effects[1].multiple_targets = true end
        elseif branch == "arrow" or projectile[branch] then
            if not weapon then
                out.reason = "weapon_unknown"
                return out
            end
            if branch == "arrow" and projectile[weapon] ~= arrow or branch ~= "arrow" and weapon ~= branch then
                out.applicability, out.reason = "not_applicable", "weapon_mismatch"
                return out
            end
            local family = sid // 1000000
            if adventurer_jobs[job] and job // 100 ~= family or cygnus_jobs[job]
                or branch == "gun" and job ~= 500 and job ~= 520 then
                out.applicability, out.reason = "not_applicable", "job_mismatch"
                return out
            end
            if branch == "gun" then
                -- 三连射杀可能改派双弹，不把本次几何套在已学三连的角色上。
                local passives = request.passives
                local triple = passives and (passives[5210000] or passives["5210000"])
                if type(triple) == "table" then triple = triple.level end
                if triple and triple > 0 then
                    out.reason = "insufficient_evidence"
                    return out
                end
                -- 双弹射击每两级一档，必须有当级 range，不回退到火枪普攻的 200。
                if not request.resource or request.resource.range ~= 200 + 15 * ((level + 1) // 2) then
                    out.reason = "skill_resource_unavailable"
                    return out
                end
            end
            out.effects[1] = physical_range(request, weapon, job)
        elseif sid == 2121005 then
            out.effects[1] = attack_effect("summon_instance_rectangle", "summon", "summon_target_count", "unknown",
                box(-200, -150, 0, 30), {"summon_position_at_attack", "obstruction"})
        else -- 3121006 / 3221005: confirmed secondary effect, not confirmation of the first hit.
            out.effects[1] = attack_effect("summon_secondary_rectangle", "selected_hit_point", "independent", "unknown",
                box(-100, -60, 100, 60), {"primary_attack", "selected_hit_point", "obstruction"})
            out.effects[1].phase = "secondary_targets"
        end
    end
    out.status = out.effects[1].status
    out.applicability = "attack_effect"
    if out.status == "partial" then out.reason = "incomplete_effect" end
    return out
end

return M
