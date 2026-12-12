-- 快捷战斗与 Web 选项共用同一个可用性判定。配置中的旧普攻模式不能覆盖本次选择。
local range = require("lib.hunt_range")
local M = {}

-- 只允许已接入单体判定的分支；资源里有 damage 不代表能对单个目标出手。
local single = {[1001004] = true, [2001004] = true, [2001005] = true,
    [3001004] = true, [3001005] = true, [4001344] = true}

local function resolve(character, inventory, id, entry)
    if not single[id] then return nil, "skill_range_unverified" end
    if not character.job or character.job // 100 ~= id // 1000000 then return nil, "job_mismatch" end
    local row = entry.resource
    if not row or not row.mpCon or row.mpCon < 0 then return nil, "skill_resource_unavailable" end
    local power = row.damage or row.mad
    local bullets = row.bulletCount or 1
    local count = row.attackCount or bullets
    if not power or power <= 0 or bullets <= 0 or count <= 0 then return nil, "skill_resource_unavailable" end
    if not character.mp then return nil, "mp_unknown" end
    if character.mp < row.mpCon then return nil, "mp_insufficient" end
    local shot = range.resolve({
        attack_mode = "skill", attack_skill_id = id, skill_mp_cost = row.mpCon, bullet_count = bullets,
    }, character, inventory)
    if shot.status == "unknown" then return nil, shot.reason end
    local effect = shot.effects[1]
    -- partial 只在 hunt_range 已用现场装备补完动作框/投射近端时才可执行。
    if effect.branch ~= "ordinary_cast" and not shot.weapon_id then return nil, "skill_range_unverified" end
    shot.power, shot.mp_cost = power * count, row.mpCon
    return shot
end

function M.choose(character, inventory, requested, options)
    local skills = character and character.skills
    if not skills then return nil, "skills_unavailable" end
    if requested then
        requested = math.tointeger(requested)
        local entry = skills[tostring(requested)] or skills[requested]
        if not entry or entry.level <= 0 then
            return nil, character.skills_complete and "skill_not_learned" or "skills_unavailable"
        end
        return resolve(character, inventory, requested, entry)
    end
    local best, reason
    for raw_id, entry in pairs(skills) do
        local id = tonumber(raw_id)
        local row = entry.resource
        if entry.level > 0 and (single[id] or (row and (row.damage or row.mad or 0) > 0)) then
            local shot, why = resolve(character, inventory, id, entry)
            if options then
                options[#options + 1] = {id = id, name = entry.name or ("技能 " .. id), level = entry.level,
                    master_level = entry.master_level, unavailable_reason = why}
            end
            if shot then
                -- 只比较当前职业的单体攻击系数；同系数优先省蓝，再按 ID 稳定决胜。
                if not best or shot.power > best.power or (shot.power == best.power and
                    (shot.mp_cost < best.mp_cost or (shot.mp_cost == best.mp_cost and id < best.skill_id))) then
                    best = shot
                end
            elseif not reason or reason == "skill_range_unverified" or why == "mp_insufficient" then
                reason = why
            end
        end
    end
    if best then return best end
    if not character.skills_complete then return nil, "skills_unavailable" end
    if reason then return nil, reason end
    if character.job ~= 0 and character.job ~= 1000 then return nil, "no_attack_skill" end
    local shot = range.resolve({attack_mode = "melee"}, character, inventory)
    if not shot.weapon_id then return nil, "skill_range_unverified" end
    return shot
end

return M
