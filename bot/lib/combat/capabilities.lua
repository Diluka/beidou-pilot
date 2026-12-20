-- 当前 tick 的知识快照。没有跨帧缓存；可用性、对象匹配与此刻的输入窗口分别回答。
-- 不提交动作。目标匹配只说明对象种类与过滤条件，空间命中和效益由预测层处理。
local effects = require("lib.skill_effects")
local buffs = require("lib.agent.condition_skills")
local ranges = require("lib.hunt_range")
local usable = require("lib.ammo").usable
local paths = require("lib.profession.skill_templates")
local M = {}

local projectile = { [3001004] = 145, [3001005] = 145, [3111006] = 145, [4001344] = 147, [4111005] = 147 }
local required = { [1111003] = { [130] = true, [140] = true }, [1311001] = { [143] = true }, [1311003] = { [143] = true } }
local melee = { [130] = true, [131] = true, [132] = true, [140] = true, [141] = true, [142] = true,
    [143] = true, [144] = true }
required[1001004], required[1001005] = melee, melee

local function weapon_id(inv)
    if not inv or inv.status ~= "ok" or inv.checksums_valid ~= true or not inv.equipped then return end
    local id = 0
    for _, item in ipairs(inv.equipped) do
        if item.slot == -11 then
            if id ~= 0 or not item.item_id then return end
            id = item.item_id
        end
    end
    return id
end

local function stock(inv, id, family, level)
    if not inv or inv.status ~= "ok" or inv.checksums_valid ~= true or not inv.items then return end
    local n = 0
    for _, item in ipairs(inv.items) do
        if (id and item.item_id == id) or (family and item.item_id // 1000 == family and usable(level, item.item_id)) then
            if not item.quantity or item.quantity < 0 then return end
            -- 不能把两个不足一次投射的弹药槽拼成一组。
            n = family and math.max(n, item.quantity) or n + item.quantity
        end
    end
    return n
end

local function resources(out, character, inventory, active, catalog, row, hp_floor)
    local id, weapon = out.id, out.weapon
    -- 只校验已学记录所属的转职链；不从模板目标或职业推断学会了某个技能。
    local source = id // 10000
    if not character.job then return "job_unknown" end
    if source ~= character.job and source ~= character.job // 1000 * 1000 then
        local path = paths.templates[paths.by_job[character.job]]
        local stage = path and paths.job_stage(path, source)
        if not stage or stage > paths.job_stage(path, character.job) then return "job_mismatch" end
    end
    local rule = buffs.rule(id)
    local weapons = required[id] or rule and rule.weapons
    local family = projectile[id]
    if weapons or family then
        if not weapon then return "inventory_unknown" end
        local kind = weapon // 10000
        if weapon == 1472063 then return "weapon_unverified" end
        if weapons and not weapons[kind] then return "weapon_mismatch" end
        if family then
            if kind ~= family and not (kind == 146 and (id == 3001004 or id == 3001005)) then
                return "weapon_mismatch"
            end
            local ammo = kind == 147 and 2070 or kind == 146 and 2061 or 2060
            local need = row.bulletConsume or row.bulletCount or (id == 3001004 and 1)
            if not need or need <= 0 then return "ammo_cost_unknown" end
            out.ammo = { family = ammo, need = need, available = stock(inventory, nil, ammo, character.level) }
            if not out.ammo.available then return "inventory_unknown" end
            if out.ammo.available < need then return "ammo_insufficient" end
        end
    end
    if row.itemCon or row.itemConNo then
        if not row.itemCon or row.itemCon <= 0 or not row.itemConNo or row.itemConNo <= 0 then return "material_unknown" end
        out.material = { id = row.itemCon, need = row.itemConNo, available = stock(inventory, row.itemCon) }
        if not out.material.available then return "inventory_unknown" end
        if out.material.available < row.itemConNo then return "material_insufficient" end
    end
    if (row.itemConsume or 0) ~= 0 or (row.moneyCon or 0) ~= 0 then return "cost_unverified" end
    if not out.action.cost then return out.action.reason end
    if not catalog then return "level_resource_unknown" end
    if not active then return "buffs_unknown" end
    local base = out.action.cost.base_mp
    if not base then return "mp_cost_unknown" end
    local percent = buffs.mp_percent(character, catalog, active)
    if base > 0 and not percent then return "passive_unknown" end
    if (row.hpCon or 0) < 0 then return "hp_cost_unknown" end
    if id == 1001005 and (row.hpCon or 0) == 0 then return "hp_cost_unknown" end
    if rule then
        if not row.time or row.time <= 0 then return "duration_unknown" end
        if rule.effects.BOOSTER and (not row.hpCon or row.hpCon == 0) then return "hp_cost_unknown" end
        if not rule.effects.BOOSTER and (row.hpCon or 0) ~= 0 then return "hp_cost_unknown" end
        for _, effect in ipairs(out.action.effects) do
            if effect.strength.missing then return "buff_strength_unknown" end
        end
    end
    local mp = buffs.mp_cost(base, percent, active)
    if not mp then return "mp_cost_unknown" end
    out.mp = mp
    local discount = active.INFINITY or active.CONCENTRATE
    if base > 0 and discount then out.mp_discount_ms = discount.remaining_ms or 0 end
    if not character.mp then return "mp_unknown" end
    if mp > character.mp then return "mp_insufficient" end
    if not character.hp or not character.max_hp then return "hp_unknown" end
    if character.hp <= 0 then return "dead" end
    if (row.hpCon or 0) > 0 and character.hp - row.hpCon <= hp_floor * character.max_hp then return "hp_floor" end
end

local function window(character, active, cooldown, row, first)
    if not active then return "buffs_unknown" end
    if active.STUN or active.SEAL or active.MONSTER_RIDING then return "restricted" end
    -- 北斗 StatEffect.calcHPChange 检查的是施法者。活死人会把群疗变成负值，
    -- 即使另一分支能打亡灵也不能提交同一技能。
    if first.kind == "restore_hp" and active.ZOMBIFY and active.ZOMBIFY.disease then return "reversed_healing" end
    if character.on_ground == nil or character.on_rope == nil or character.action_idle == nil then return "posture_unknown" end
    if character.on_rope or not character.on_ground or not character.action_idle then return "posture_busy" end
    -- 快速移动有独立的原生冷却，不因 IMG 没有 cooltime 就放行。落点仍由具体移动候选验证。
    local teleport = first.kind == "displacement"
    if teleport and not first.geometry.distance then return "distance_unknown" end
    if (row.cooltime or 0) < 0 or (cooldown == nil and (teleport or (row.cooltime or 0) > 0)) then
        return "cooldown_unknown"
    end
    if cooldown and cooldown > 0 then return "cooldown" end
end

-- 非伤害分支不能因为同一技能有伤害要求而丢失。缺模板或未见目标均不返回肯定。
function M.matches(effect, target)
    if not target then return nil, "target_unknown" end
    if effect.target == "self" then return target.kind == "self" end
    if effect.target == "self_and_party" then
        if target.kind == "self" then return true end
        if target.kind ~= "party" then return false end
        if effect.target_filter == "unverified" then return nil, "selection_unknown" end
        -- 本端玩家表不含姿态。仅在可见且有接收端存活实读时采用服务端的活人条件，
        -- 这仍只是选取机会；显式复活姿态优先排除。
        if target.present and target.revive_pose == nil and target.observed_ms and (target.hp or 0) > 0 then return true end
        if target.present == nil or target.revive_pose == nil then return nil, "party_pose_unknown" end
        return target.present and not target.revive_pose
    end
    if target.kind ~= "monster" then return false end
    if effect.target_filter == "undead" then
        if type(target.undead) ~= "boolean" then return nil, "undead_unknown" end
        return target.undead
    end
    return true
end

-- catalog 是本端 condition_catalog，remaining 为可选的各技能剩余冷却秒数，非墙钟。
local function unavailable(out, reason)
    out.reason, out.dispatch_reason = reason, reason
    out.usable, out.dispatchable = false, false
    return out
end

function M.inspect(game, id, catalog, remaining, hp_floor)
    local c, inv = game.character, game.inventory
    local out = { id = id, weapon = weapon_id(inv) }
    local entry = c and c.skills and (c.skills[tostring(id)] or c.skills[id])
    if not entry or entry.level == 0 then
        if c and c.skills and (entry or c.skills_complete) then
            out.learned = false
            return unavailable(out, "not_learned")
        end
        return unavailable(out, "skills_unknown")
    end
    if not entry.level or not math.tointeger(entry.level) or entry.level < 1 then
        return unavailable(out, "level_unknown")
    end
    out.learned, out.level = true, entry.level
    local skills = catalog and catalog.skills
    local level_row = skills and skills[id] and skills[id][entry.level]
    local row = {}
    for key, value in pairs(level_row or {}) do row[key] = value end
    for key, value in pairs(entry.resource or {}) do
        if row[key] ~= nil and row[key] ~= value then
            return unavailable(out, "resource_conflict")
        end
        row[key] = value
    end
    out.action = effects.describe({ action = "skill", skill_id = id, level = entry.level, job = c.job,
        weapon = out.weapon, resource = row, passives = c.skills, passives_complete = c.skills_complete, catalog = catalog })
    if out.action.classification == "passive" then
        return unavailable(out, "passive")
    end
    local active
    if c.buffs_status == "ok" and c.buffs then
        active = {}
        for _, buff in ipairs(c.buffs) do active[buff.stat] = buff end
    end
    out.reason = resources(out, c, inv, active, level_row and skills, row, hp_floor or 0.3)
    -- 武器种类相符不代表当前客户端有可用动作框。只用现有原版 profile 补完，不能拿 range 字段顶替。
    local first = out.action.effects[1]
    if not out.reason and first and first.kind == "damage" and first.branch ~= "ordinary_cast" then
        local shot = ranges.resolve({ attack_mode = "skill", attack_skill_id = id, skill_mp_cost = 0,
            bullet_count = out.ammo and out.ammo.need }, c, inv)
        if shot.weapon_id and shot.skill_id == id then
            first.geometry = shot.effects[1].geometry
            first.obstruction = shot.effects[1].obstruction
            out.profile = shot.weapon_id
        else
            out.range_reason = "skill_range_unverified"
        end
    end
    out.usable = out.reason == nil
    out.dispatch_reason = out.reason or window(c, active, remaining and remaining[id], row, first) or out.range_reason
    out.dispatchable = out.dispatch_reason == nil
    return out
end

function M.list(game, catalog, remaining, hp_floor)
    local c, result = game.character, {}
    for key in pairs(c and c.skills or {}) do
        local id = tonumber(key)
        if id then result[id] = M.inspect(game, id, catalog, remaining, hp_floor) end
    end
    return result, c ~= nil and c.skills ~= nil and c.skills_complete == true
end

return M
