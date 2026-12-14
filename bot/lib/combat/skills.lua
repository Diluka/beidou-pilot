-- 快捷战斗与 Web 选项共用同一个可用性判定。配置中的旧普攻模式不能覆盖本次选择。
local range = require("lib.hunt_range")
local config = require("lib.config")
local M = {}

-- 资源中的伤害系数、目标数只描述效果，不能代替已核验的射程和职业分支。
local single = {[1001004] = true, [2001004] = true, [2001005] = true,
    [3001004] = true, [3001005] = true, [4001344] = true}
local area_jobs = {
    [1001005] = {[100]=true, [110]=true, [111]=true, [112]=true, [120]=true,
        [121]=true, [122]=true, [130]=true, [131]=true, [132]=true},
    [2111002] = {[211]=true, [212]=true},
    [2321008] = {[232]=true},
}

local function resolve(character, inventory, id, entry, hp_floor)
    local jobs = area_jobs[id]
    if not single[id] and not (jobs and hp_floor) then return nil, "skill_range_unverified" end
    if not character.job or character.job // 100 ~= id // 1000000 or jobs and not jobs[character.job] then
        return nil, "job_mismatch"
    end
    local row = entry.resource
    if not row or not row.mpCon or row.mpCon < 0 then return nil, "skill_resource_unavailable" end
    local power = row.damage or row.mad
    local bullets = row.bulletCount or 1
    local count = row.attackCount or bullets
    local consumed = row.bulletConsume or bullets
    local hp_cost = row.hpCon or 0
    if not power or power <= 0 or bullets <= 0 or count <= 0 or consumed <= 0 or hp_cost < 0
        or jobs and (not row.mobCount or row.mobCount < 2)
        or id == 1001005 and hp_cost == 0 then return nil, "skill_resource_unavailable" end
    if not character.mp then return nil, "mp_unknown" end
    -- 先核验指定技能，不让 range.resolve 因缺蓝改查普攻而掩盖等级或武器错误。
    local shot = range.resolve({
        attack_mode = "skill", attack_skill_id = id, skill_mp_cost = 0, bullet_count = consumed,
    }, character, inventory)
    if shot.status == "unknown" then return nil, shot.reason end
    local effect = shot.effects[1]
    -- partial 只在 hunt_range 已用现场装备补完动作框/投射近端时才可执行。
    if effect.branch ~= "ordinary_cast" and not shot.weapon_id then return nil, "skill_range_unverified" end
    if hp_cost > 0 and (not character.hp or not character.max_hp or character.max_hp <= 0
        or character.hp - hp_cost <= (hp_floor or 0) * character.max_hp) then return nil, "hp_floor" end
    if character.mp < row.mpCon then return nil, "mp_insufficient" end
    shot.power, shot.mp_cost = power * count, row.mpCon
    shot.mob_count, shot.hp_cost = jobs and row.mobCount or 1, hp_cost
    return shot
end

local function requested(character, inventory, id, kind, hp_floor)
    id = math.tointeger(id)
    local entry = character.skills[tostring(id)] or character.skills[id]
    if not entry or entry.level <= 0 then
        return nil, character.skills_complete and "skill_not_learned" or "skills_unavailable"
    end
    if kind == "single" and area_jobs[id] or kind == "area" and single[id] then
        return nil, "skill_kind_mismatch"
    end
    return resolve(character, inventory, id, entry, hp_floor)
end

-- 独立战斗不传 hp_floor，维持原来的单攻范围。Hunt 在同一次遍历中分别择优，并可生成菜单。
local function automatic(character, inventory, options, hp_floor)
    local result, reason = {}, nil
    for raw_id, entry in pairs(character.skills) do
        local id = tonumber(raw_id)
        local row = entry.resource
        if entry.level > 0 and (single[id] or hp_floor and area_jobs[id] or (row and (row.damage or row.mad or 0) > 0)) then
            local shot, why = resolve(character, inventory, id, entry, hp_floor)
            local kind = (area_jobs[id] or not single[id] and row and (row.mobCount or 0) > 1) and "area" or "single"
            if options then
                options[#options + 1] = {id = id, name = entry.name or ("技能 " .. id), level = entry.level, kind = kind,
                    master_level = entry.master_level, unavailable_reason = why}
            end
            if shot then
                local best = result[kind]
                -- 只在同一槽内比较单个目标的系数；同系数优先省蓝，再按 ID 稳定决胜。
                if not best or shot.power > best.power or (shot.power == best.power and
                    (shot.mp_cost < best.mp_cost or (shot.mp_cost == best.mp_cost and id < best.skill_id))) then
                    result[kind] = shot
                end
            elseif not reason or reason == "skill_range_unverified" or why == "mp_insufficient" then
                reason = why
            end
        end
    end
    if result.single or result.area then return result end
    if not character.skills_complete then return nil, "skills_unavailable" end
    if reason then return nil, reason end
    if character.job ~= 0 and character.job ~= 1000 then return nil, "no_attack_skill" end
    local shot = range.resolve({attack_mode = "melee"}, character, inventory)
    if not shot.weapon_id then return nil, "skill_range_unverified" end
    shot.mob_count, shot.hp_cost, shot.mp_cost, shot.power = 1, 0, 0, 1
    return {single = shot}
end

function M.choose(character, inventory, id, options)
    if not character or not character.skills then return nil, "skills_unavailable" end
    if id then return requested(character, inventory, id) end
    local result, reason = automatic(character, inventory, options)
    return result and result.single, reason
end

local temporary = {mp_insufficient = true, projectile_ammo_unverified = true, hp_floor = true}

-- 仅在没有替代攻击时判断。观察暂缺先停手重读；不能假定未托管的角色会用药或补货。
function M.stop_reason(root, reason)
    if reason == "skills_unavailable" or reason == "mp_unknown" then return nil end
    if reason == "mp_insufficient" and config.enabled(root, "potions") then return nil end
    if reason == "projectile_ammo_unverified" and config.enabled(root, "restock") then return nil end
    return reason
end

function M.loadout(character, inventory, spec, options)
    if not character or not character.skills then return nil, "skills_unavailable" end
    local floor = spec.hp_floor or 0.3
    if not spec.skill_id and not spec.area_skill_id then return automatic(character, inventory, options, floor) end
    if options then automatic(character, inventory, options, floor) end
    -- 任一手选即关闭自动补槽；缺蓝、弹药或生命余量只暂时移除对应项，非法配置拒绝整份。
    local result, reason = {}, nil
    for kind, id in pairs({single = spec.skill_id, area = spec.area_skill_id}) do
        local shot, why = requested(character, inventory, id, kind, floor)
        if not shot and not temporary[why] then return nil, why end
        result[kind] = shot
        if not reason or why == "mp_insufficient" then reason = why end
    end
    if not result.single and not result.area then return nil, reason end
    return result
end

return M
