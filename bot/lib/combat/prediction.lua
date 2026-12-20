-- 只比较下一次行动。输入为同拍的能力查询、本人、同队其他成员和活动怪数组。
-- inside 表示满足选取条件，不表示命中；所有增量均为条件上界，不能当作实收。
local capabilities = require("lib.combat.capabilities")
local effects = require("lib.skill_effects")
local ranges = require("lib.hunt_range")
local curable = require("lib.agent.condition_items").curable
local M = {}

local function recipient(effect, stance, target)
    if target.kind == "self" then return "inside" end
    if effect.target == "self" or target.present == false or target.revive_pose then return "outside" end
    local box = effect.geometry
    if not box or not target.x or not target.y then return "unknown", "party_range_unknown" end
    local x, y = target.x - stance.x, target.y - stance.y
    if x < box.min_x or x > box.max_x or y < box.min_y or y > box.max_y then return "outside" end
    if x == box.min_x or x == box.max_x or y == box.min_y or y == box.max_y then return "unknown", "point_edge" end
    local ok, reason = capabilities.matches(effect, target)
    if ok == nil then return "unknown", reason end
    return ok and "inside" or "outside"
end

local function benefit(row, effect, target, travel_ms)
    if effect.kind == "restore_hp" then
        if not target.hp or not target.max_hp or target.hp <= 0 or target.max_hp < target.hp then
            row.unknown = "health_unknown"
        else
            row.max_gain = target.max_hp - target.hp
            if row.max_gain > 0 then row.unknown = effect.strength.missing end
        end
    elseif effect.kind == "attribute" then
        local states = target.states
        local strength = effect.strength.value
        if not states or not strength then row.unknown = "strength_unknown"; return end
        local current = states["buff:" .. effect.stat]
        if current and not current.value then row.unknown = "strength_unknown"; return end
        row.remaining_ms = current and current.remaining_ms
        -- 同属性只取提升的部分；持续时间收益另算。复合编码不能做标量减法。
        if effect.stat == "SHARP_EYES" then row.unknown = "compound_strength"; return end
        if current and travel_ms ~= 0 and (not travel_ms or not current.remaining_ms or current.remaining_ms <= travel_ms) then
            current, row.unknown = nil, "coverage_at_arrival"
        end
        local sign = effect.stat == "BOOSTER" and -1 or 1
        row.max_gain = math.max(0, sign * (strength - (current and current.value or 0)))
    elseif effect.kind == "cleanse" then
        local chance = effect.strength.value
        if not target.states or not chance or chance > 100 then row.unknown = "removable_conditions"; return end
        row.chance, row.max_gain, row.cleanses = chance, 0, {}
        for stat in pairs(curable) do
            if target.states["disease:" .. stat] then
                row.cleanses[stat] = true
                row.max_gain = row.max_gain + 1
            end
        end
        if chance < 100 then row.unknown = "chance_result" end
    elseif effect.kind == "displacement" then
        row.distance, row.unknown = effect.geometry.distance, "valid_landing"
    else
        row.unknown = "removable_conditions"
    end
end

local function recipients(scene, stance, effect, travel_ms)
    local result = { kind = effect.kind, stat = effect.stat, targets = {}, selected = 0, duration = effect.duration }
    local seen, possible, invalid = {}, 0, false
    local function add(target)
        if not target.id or seen[target.id] then invalid = true; return end
        seen[target.id] = true
        local status, reason = recipient(effect, stance, target)
        local row = { id = target.id, kind = target.kind, status = status, reason = reason }
        result.targets[#result.targets + 1] = row
        if status ~= "outside" then possible = possible + 1 end
        if status == "inside" then
            result.selected = result.selected + 1
            benefit(row, effect, target, travel_ms)
        elseif status == "unknown" then
            result.uncertain = reason
        end
    end
    add(scene.actor)
    if effect.target == "self_and_party" then
        for _, member in ipairs(scene.party or {}) do add(member) end
        if not scene.party_complete or not scene.party then
            result.uncertain = "party_incomplete"
        elseif invalid then
            result.uncertain = "recipient_identity"
        elseif effect.count_role == "selected_first" then
            -- 姿态、坐标或贴边未知只影响这一名队员；预留不代表实际选中或有治疗收益。
            result.reserved = possible
        end
    end
    return result
end

-- 只对已单独过滤过对象的几何查询使用，不能作为独立出手许可。
function M.geometry(action, effect)
    local geometry = effect.geometry
    local scaled = geometry.kind == "scaled_rectangle"
    if scaled then
        local box = { kind = "rectangle" }
        for _, k in ipairs({ "min_x", "min_y", "max_x", "max_y" }) do
            box[k] = math.modf(geometry.raw[k] * geometry.factor)
        end
        geometry = box
    end
    return { skill_id = action.skill_id, effects = { { target = effect.target, origin = effect.origin,
        facing = effect.facing, branch = effect.branch, geometry = geometry, obstruction = effect.obstruction } } }
end

local function damage(action, effect, scene, stance, facing, selected, moving)
    local result = { kind = "damage", targets = {}, eligible = 0 }
    result.limit, result.uncertain = effects.monster_limit(action, selected)
    local view = M.geometry(action, effect)
    local geometry = view.effects[1].geometry
    local scaled = effect.geometry.kind == "scaled_rectangle"
    -- 观察层以原生对象号为键；物理投射物的遮挡扫描则要求稠密数组。
    local mobs, seen = {}, {}
    for _, mob in pairs(scene.mobs or {}) do
        local id = mob.object_id
        if not id or seen[id] then result.uncertain = "monster_identity"; result.limit = nil; return result end
        seen[id] = true
        mobs[#mobs + 1] = mob
    end
    table.sort(mobs, function(a, b) return a.object_id < b.object_id end)
    for _, mob in ipairs(mobs) do
        local id = mob.object_id
        local ok, reason = capabilities.matches(effect, mob)
        local status = "outside"
        if ok ~= false and mob.active ~= false then
            local terrain
            if not moving then terrain = scene.terrain_query end
            local filter_reason = reason
            status, reason = ranges.evaluate(view, stance, mob, facing, terrain, scene, mobs)
            if scaled and status == "outside" then
                local r = mob.attack_rect
                if r.left <= stance.x + geometry.max_x and r.right >= stance.x + geometry.min_x
                    and r.top <= stance.y + geometry.max_y and r.bottom >= stance.y + geometry.min_y then
                    status, reason = "unknown", "scaled_edge"
                end
            end
            if ok == nil and status ~= "outside" then status, reason = "unknown", filter_reason end
        end
        local row = { object_id = id, status = status, reason = reason }
        result.targets[#result.targets + 1] = row
        if status == "inside" then
            result.eligible = result.eligible + 1
            row.unknown = effect.strength.missing or "damage_formula"
        elseif status ~= "outside" then
            result.uncertain = result.uncertain or reason or status
        end
    end
    if not scene.monsters_complete or not scene.mobs then result.uncertain = "monsters_incomplete" end
    if result.limit then
        result.capped = result.eligible > result.limit
        if not result.uncertain then result.max_targets = math.min(result.eligible, result.limit) end
        if result.capped then result.uncertain = result.uncertain or "selection_order" end
    end
    return result
end

-- scene.actor.kind=self；party 只含同队、同一快照的其他成员，kind=party；mobs 为本端观察投影。
-- 保持行动可带当前持续动作的下一次能力；若没有新出手，保留剩余占用，不虚构额外施法。
function M.predict(scene, candidate)
    local keep, moving = candidate.kind == "keep", candidate.kind == "move_cast"
    local cap = candidate.capability
    local cost = { travel_ms = 0, interrupt_ms = keep and 0 or candidate.interrupt_ms }
    local out = { kind = candidate.kind, cost = cost, effects = {}, recheck = moving }
    if keep and not cap then
        cost.action_ms, cost.mp, cost.hp = candidate.remaining_ms, 0, 0
        return out
    end
    if not keep and not moving and candidate.kind ~= "cast" then out.reason = "candidate_unknown"; return out end
    if not cap or not cap.action or not cap.action.cost then
        out.reason = cap and cap.reason or "capability_unknown"
        return out
    end
    local action, actor = cap.action, scene.actor
    local base = action.cost
    out.skill_id = action.skill_id
    cost.mp, cost.hp, cost.action_ms = cap.mp, base.base_hp or 0, candidate.action_ms or base.action_ms
    cost.item, cost.quantity = base.item, base.quantity
    cost.ammo = cap.ammo and cap.ammo.need or base.ammo
    if moving then
        cost.travel_ms = candidate.travel_ms
        if cap.mp_discount_ms and (not cost.travel_ms or cap.mp_discount_ms <= cost.travel_ms) then
            cost.mp, cost.unknown = nil, "mp_discount_at_arrival"
        end
    end
    if not cap.dispatchable then out.reason = cap.dispatch_reason or "unavailable"; return out end
    if not actor or actor.kind ~= "self" or not actor.id then out.reason = "actor_unknown"; return out end
    local point = actor
    if moving then
        if not candidate.reachable then out.reason = "route_unverified"; return out end
        point = candidate.position
    end
    if not point or not point.x or not point.y then out.reason = "origin_unknown"; return out end
    local stance = { x = point.x, y = point.y, magic_origin_is_caster = actor.magic_origin_is_caster }
    if not moving then stance.attack_profile = actor.attack_profile end
    local selected, reserved
    for _, effect in ipairs(action.effects) do
        local result
        if effect.kind == "damage" then
            result = damage(action, effect, scene, stance, candidate.facing, selected, moving)
            if not moving and reserved and result.uncertain == "recipient_count_unknown" then
                -- 精确上限仍是未知。只给原地比较保留最大占位下的选怪预算，不填 max_targets。
                result.reserved_limit = effects.monster_limit(action, reserved)
            end
        else
            result = recipients(scene, stance, effect, cost.travel_ms)
            if effect.count_role == "selected_first" then
                reserved = result.reserved
                if not result.uncertain then selected = result.selected end
            end
        end
        out.effects[#out.effects + 1] = result
    end
    return out
end

return M
