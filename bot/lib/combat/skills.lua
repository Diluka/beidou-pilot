-- 快捷战斗与 Web 选项共用同一个可用性判定。
local range = require("lib.hunt_range")
local slot = require("lib.skill_range").slot
local paths = require("lib.profession.skill_templates")
local config = require("lib.config")
local M = {}

local function resolve(character, inventory, id, entry, kind, allow_area)
    if not kind or kind == "area" and not allow_area then return nil, "skill_range_unverified" end
    if not character.job or not paths.belongs(character.job, id) then return nil, "job_mismatch" end
    local row = entry.resource
    if not row or not row.mpCon or row.mpCon < 0 then return nil, "skill_resource_unavailable" end
    local power = row.damage or row.mad
    local bullets = row.bulletCount or 1
    local count = row.attackCount or bullets
    local consumed = row.bulletConsume or bullets
    local hp_cost = row.hpCon or 0
    if not power or power <= 0 or bullets <= 0 or count <= 0 or consumed <= 0 or hp_cost < 0
        or kind == "area" and (not row.mobCount or row.mobCount < 2)
        or id == 1311001 and not row.attackCount
        or id == 3111006 and not row.bulletCount
        or id == 1001005 and hp_cost == 0 then return nil, "skill_resource_unavailable" end
    if not character.mp then return nil, "mp_unknown" end
    local shot = range.query(id, character, inventory)
    if shot.status == "unknown" then return nil, shot.reason end
    local effect = shot.effects[1]
    -- partial 只在 hunt_range 已用现场装备补完动作框/投射近端时才可执行。
    if effect.branch ~= "ordinary_cast" and not shot.weapon_id then return nil, "skill_range_unverified" end
    if hp_cost > 0 and (not character.hp or character.hp <= hp_cost) then return nil, "hp_insufficient" end
    if not shot.mp_cost then return nil, "mp_unknown" end
    if character.mp < shot.mp_cost then return nil, "mp_insufficient" end
    shot.power = power * count
    shot.mob_count, shot.hp_cost = kind == "area" and row.mobCount or 1, hp_cost
    return shot
end

local function requested(character, inventory, id, kind)
    id = math.tointeger(id)
    local entry = character.skills[tostring(id)] or character.skills[id]
    if not entry or entry.level <= 0 then
        return nil, character.skills_complete and "skill_not_learned" or "skills_unavailable"
    end
    local actual, reason = slot(id, entry.resource)
    if reason then return nil, reason end
    if kind and actual and kind ~= actual then return nil, "skill_kind_mismatch" end
    return resolve(character, inventory, id, entry, actual, kind == "area")
end

-- 独立战斗只选单攻。Hunt 在同一次遍历中分别择优，并可生成菜单。
local function automatic(character, inventory, options, allow_area)
    local result, reason = {}, nil
    for raw_id, entry in pairs(character.skills) do
        local id = tonumber(raw_id)
        local row = entry.resource
        local kind, missing = slot(id, row)
        if entry.level > 0 and (kind or missing or (row and (row.damage or row.mad or 0) > 0)) then
            local shot, why = resolve(character, inventory, id, entry, kind, allow_area)
            why = missing or why
            if options then
                local label = kind or (row and (row.mobCount or 0) > 1 and "area" or "single")
                options[#options + 1] = {id = id, name = entry.name or ("技能 " .. id), level = entry.level, kind = label,
                    master_level = entry.master_level, unavailable_reason = why}
            end
            if shot then
                local best = result[kind]
                -- 只在同一槽内比较单个目标的系数；同系数优先省蓝，再按 ID 稳定决胜。
                if not best or shot.power > best.power or (shot.power == best.power and
                    (shot.mp_cost < best.mp_cost or (shot.mp_cost == best.mp_cost and id < best.skill_id))) then
                    result[kind] = shot
                end
            elseif not reason or reason == "skill_range_unverified" or why == "mp_insufficient" or why == "hp_insufficient" then
                reason = why
            end
        end
    end
    if result.single or result.area then return result end
    if not character.skills_complete then return nil, "skills_unavailable" end
    -- 没有能用于当前武器的攻击技能就普攻。已选技但资源短缺时仍由用药、补货处理。
    if reason and reason ~= "weapon_mismatch" and reason ~= "skill_range_unverified" and reason ~= "job_mismatch" then
        return nil, reason
    end
    local shot = range.query(nil, character, inventory)
    if shot.status == "unknown" then return nil, shot.reason end
    if not shot.weapon_id then return nil, reason or "skill_range_unverified" end
    shot.mob_count, shot.hp_cost, shot.mp_cost, shot.power = 1, 0, 0, 1
    return {single = shot}
end

function M.choose(character, inventory, id, options)
    if not character or not character.skills or character.skills_complete == false then return nil, "skills_unavailable" end
    if id then return requested(character, inventory, id) end
    local result, reason = automatic(character, inventory, options)
    return result and result.single, reason
end

M.temporary = {mp_insufficient = true, projectile_ammo_unverified = true, hp_insufficient = true}

function M.observation_pending(reason)
    return reason == "skills_unavailable" or reason == "mp_unknown" or reason == "inventory_unknown"
        or reason == "profile_pending"
end

-- 读不到不等于卸下或换装。上次核实的编号只用于识别同一武器缺样，绝不据此出手。
function M.pending_weapon(c, inv, verified, reason)
    if reason == "profile_pending" then return reason end
    if reason ~= "weapon_unknown" and reason ~= "skill_range_unverified" then return end
    if not inv or inv.status ~= "ok" or not inv.checksums_valid or not inv.equipped then return "inventory_unknown" end
    if not c.attack_profile and verified then
        for _, item in ipairs(inv.equipped) do
            if item.slot == -11 and item.item_id == verified then return "profile_pending" end
        end
    end
end

-- 仅在没有替代攻击时判断。观察暂缺先停手重读；不能假定未托管的角色会用药或补货。
function M.stop_reason(root, reason)
    if M.observation_pending(reason) then return nil end
    if (reason == "mp_insufficient" or reason == "hp_insufficient") and config.enabled(root, "potions") then return nil end
    if reason == "projectile_ammo_unverified" and config.enabled(root, "restock") then return nil end
    return reason
end

function M.loadout(character, inventory, spec, options)
    if not character or not character.skills or character.skills_complete == false then return nil, "skills_unavailable" end
    if not spec.skill_id and not spec.area_skill_id then return automatic(character, inventory, options, true) end
    if options then automatic(character, inventory, options, true) end
    -- 任一手选即关闭自动补槽；缺蓝、弹药或生命余量只暂时移除对应项，非法配置拒绝整份。
    local result, reason = {}, nil
    for kind, id in pairs({single = spec.skill_id, area = spec.area_skill_id}) do
        local shot, why = requested(character, inventory, id, kind)
        if not shot and not M.temporary[why] then return nil, why end
        result[kind] = shot
        if not reason or why == "mp_insufficient" or why == "hp_insufficient" then reason = why end
    end
    if not result.single and not result.area then return nil, reason end
    return result
end

return M
