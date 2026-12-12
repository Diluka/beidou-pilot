-- 快捷战斗与 Web 选项共用同一个可用性判定。配置中的旧普攻模式不能覆盖本次选择。
local catalog = require("lib.v17_skill_catalog")
local range = require("lib.hunt_range")
local M = {}

local function resolve(character, inventory, id, level)
    local stats = catalog.single[id] and catalog.single[id][level]
    if not stats then return nil, "skill_range_unverified" end
    if not character.job or character.job // 100 ~= id // 1000000 then return nil, "job_mismatch" end
    if not character.mp then return nil, "mp_unknown" end
    if character.mp < stats.mp then return nil, "mp_insufficient" end
    local shot = range.resolve({
        attack_mode = "skill", attack_skill_id = id, skill_mp_cost = stats.mp, bullet_count = stats.bullets,
    }, character, inventory)
    if shot.status == "unknown" then return nil, shot.reason end
    local effect = shot.effects[1]
    -- partial 只在 hunt_range 已用现场装备补完动作框/投射近端时才可执行。
    if effect.branch ~= "ordinary_cast" and not shot.weapon_id then return nil, "skill_range_unverified" end
    shot.power, shot.mp_cost = stats.power, stats.mp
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
        return resolve(character, inventory, requested, entry.level)
    end
    local best, reason
    for raw_id, entry in pairs(skills) do
        local id = tonumber(raw_id)
        local name = catalog[id]
        if name and entry.level > 0 then
            local shot, why = resolve(character, inventory, id, entry.level)
            if options then
                options[#options + 1] = {id = id, name = name, level = entry.level,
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
