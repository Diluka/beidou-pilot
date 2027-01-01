-- Attack geometry is distinct from navigation safety and native cast admission.
local skill_range = require("lib.skill_range")
local ammo = require("lib.ammo")
local costs = require("lib.agent.condition_skills")
local M = {}

-- V17 站立动作选择器。只列该机制可能选用的动作，不把同一形象的俯卧、蓄力、
-- 其他职业动作混进来。具体坐标由原生按实装、动作组和攻击形象从本端资源读取。
local swings = {
    [1] = {"swingO1", "swingO2", "swingO3", "stabO1", "stabO2", "swingOF", "stabOF"},
    [2] = {"swingP1", "swingP2", "swingT2", "stabT1", "stabT2", "swingPF", "stabTF"},
    [5] = {"swingT1", "swingT2", "swingT3", "stabO1", "stabO2", "swingTF", "stabOF"},
}
local projectiles = {
    [145] = {family = "bow", action_set = 3, ammo = 2060, "swingT1", "swingT3"},
    [146] = {family = "crossBow", action_set = 4, ammo = 2061, "swingT1", "stabT1"},
    [147] = {family = "swordOL", action_set = 7, ammo = 2070, "stabO1", "stabO2"},
    [149] = {family = "gun", action_set = 9, ammo = 2330, "swingT1", "swingT2"},
}

local function rectangles(profile, names, count)
    local boxes = {}
    for i = 1, count do
        local variants = profile.actions[names[i]]
        if not variants or #variants == 0 then return end
        for _, raw in ipairs(variants) do
            -- 原框朝左。每个变体独立求交；缺少候选时不能把剩下的框当作必然选择。
            boxes[#boxes + 1] = {-raw[3], raw[2], -raw[1], raw[4]}
        end
    end
    return boxes
end

function M.ammo_requirement(kind, row, fallback)
    local need = row.bulletConsume or row.bulletCount or fallback
    -- 双弹射击的等级表必须明确两发，不能按普攻一发推断。
    if kind == 149 and (row.bulletCount ~= 2 or need ~= 2) then return end
    return projectiles[kind].ammo, need
end

-- 查询不给动作授权，不因缺蓝偷偷换成普通攻击。资源提示不流入求交或施放兜底。
function M.query(skill_id, character, inventory, bullet_count)
    local weapon
    if inventory and inventory.status == "ok" and inventory.checksums_valid == true
        and type(inventory.equipped) == "table" then
        weapon = 0
        for _, item in ipairs(inventory.equipped) do
            if item.slot == -11 then
                weapon = item.item_id
                break
            end
        end
    end
    local skills = character.skills
    local learned = skill_id and skills and (skills[tostring(math.tointeger(skill_id))] or skills[skill_id])
    local attack = skill_range.resolve({
        action = skill_id and "skill" or "attack", skill_id = skill_id,
        level = learned and learned.level or nil, resource = learned and learned.resource, weapon = weapon, job = character.job,
        passives = skills, passives_complete = character.skills_complete,
    })
    if learned then
        local hints = learned.resource or learned.range_hints or {}
        attack.raw = {level = learned.level, lt = hints.lt, rb = hints.rb, range = hints.range,
            summon_attacks = learned.summon_attacks}
        if learned.resource and learned.resource.mpCon then
            attack.mp_cost = costs.attack_mp(character, learned.resource.mpCon)
        end
    end
    local effect, profile = attack.effects[1], character.attack_profile
    if effect and effect.evidence == "melee_skill_rectangle" then
        -- 武器已由技能分支核对；原版取等级框，不访问普通挥击动作表。
        attack.weapon_id = weapon
        return attack
    end
    if not effect or not weapon or not profile or profile.weapon_id ~= weapon then return attack end
    local actions = projectiles[weapon // 10000]
    local g = effect.geometry
    if profile.actions_pending and (g.kind == "action_rectangle" and swings[profile.action_set]
        or effect.evidence == "physical_projectile" and actions and actions.action_set == profile.action_set
            and actions.family == profile.family and weapon ~= 1472063) then
        attack.status, attack.reason, attack.effects = "unknown", "profile_pending", {}
        return attack
    end
    if not profile.actions then return attack end
    if g.kind == "action_rectangle" then
        local names = swings[profile.action_set]
        if not names then return attack end
        -- 普攻只用常规动作，挥击技能还要计入两种终结动作。
        g.boxes = rectangles(profile, names, skill_id and #names or #names - 2)
        if not g.boxes then return attack end
        g.far_x = 0
        for _, box in ipairs(g.boxes) do g.far_x = math.max(g.far_x, box[3], -box[1]) end
        effect.obstruction = "ignore_terrain"
    elseif effect.evidence == "physical_projectile" and g.far_x and actions and weapon ~= 1472063
        and profile.family == actions.family and profile.action_set == actions.action_set then
        local guard = rectangles(profile, actions, #actions)
        if not guard then return attack end
        local family, need = actions.ammo, 1
        if skill_id then family, need = M.ammo_requirement(weapon // 10000, learned.resource or {}, bullet_count or 1) end
        if not need then
            attack.status, attack.reason, attack.effects = "unknown", "skill_resource_unavailable", {}
            return attack
        end
        local available = ammo.stock(inventory, family, character.level)
        if not available or available < need then
            attack.status, attack.effects = "unknown", {}
            attack.reason = available and "projectile_ammo_unverified" or "inventory_unknown"
            return attack
        end
        -- 原版近挥探测早退时使用 65，否则从每个候选动作框得到扫描起点。
        local near, seen = {65}, {[65] = true}
        for _, rect in ipairs(guard) do
            local x = math.max(rect[1] + 1, math.min(65, rect[3]))
            if not seen[x] then near[#near + 1], seen[x] = x, true end
        end
        table.sort(near)
        g.near_candidates, g.melee_guard = near, guard
    else
        return attack
    end
    attack.weapon_id = weapon
    effect.missing, effect.status, attack.status, attack.reason = {}, "known", "known", nil
    return attack
end

-- Input rectangles come from native facts, not a monster template size or its foot point.
local function is_rect(rect)
    return type(rect) == "table" and type(rect.left) == "number" and type(rect.right) == "number"
        and type(rect.top) == "number" and type(rect.bottom) == "number"
        and rect.left < rect.right and rect.top < rect.bottom
end

local function spatial_overlap(attack, stance, mob, direction)
    if attack.applicability == "not_applicable" then return "unknown", attack.reason end
    local effect = attack.effects and attack.effects[1]
    if not effect then return "unknown", attack.reason or "effect_unknown" end
    if effect.target ~= "monster" or effect.target_filter ~= nil then return "unknown", "target_filter_unobserved" end
    if effect.origin ~= "caster" then return "unknown", "attack_origin_unknown" end
    if effect.branch == "ordinary_cast" and stance.magic_origin_is_caster ~= true then
        return "unknown", "magic_origin_unknown"
    end
    if not is_rect(mob.attack_rect) then return "unknown", "target_rect_unknown" end
    if effect.facing ~= "independent" and direction ~= "left" and direction ~= "right" then
        return "unknown", "facing_unknown"
    end
    local sign = direction == "left" and -1 or 1
    local r, g = mob.attack_rect, effect.geometry
    local left, right = r.left - stance.x, r.right - stance.x
    if sign == -1 then left, right = -right, -left end
    local top, bottom = r.top - stance.y, r.bottom - stance.y
    local function overlaps_x(x1, x2) return left < x2 and right > x1 end
    local function overlaps_y(y1, y2) return top < y2 and bottom > y1 end
    if g.kind == "forward_bands" then
        -- The native scanner can reverse. A lone far endpoint cannot exclude.
        if not g.far_x or not (g.near_x or g.near_candidates) then return "unknown", "projectile_bounds_unknown" end
        local hits, in_x = 0, false
        local near = g.near_candidates or {g.near_x}
        for _, start in ipairs(near) do
            if start > g.far_x then return "unknown", "projectile_bounds_unknown" end
            if overlaps_x(start, g.far_x) then
                in_x = true
                for x = start, g.far_x - 1, g.band_width do
                    local half_height = x // g.half_height.divisor
                    if half_height > 0 and overlaps_x(x, math.min(x + g.band_width, g.far_x))
                        and overlaps_y(g.center_y - half_height, g.center_y + half_height) then
                        hits = hits + 1
                        break
                    end
                end
            end
        end
        if hits == 0 then return "outside", in_x and "out_of_range_y" or "out_of_range_x" end
        if hits ~= #near then return "unknown", "projectile_scan_varies" end
    elseif g.kind == "rectangle" then
        if not overlaps_x(g.min_x, g.max_x) then return "outside", "out_of_range_x" end
        if not overlaps_y(g.min_y, g.max_y) then return "outside", "out_of_range_y" end
    elseif g.kind == "action_rectangle" then
        if not g.boxes then return "unknown", "action_rect_unknown" end
        local hits, in_x = 0, false
        for _, box in ipairs(g.boxes) do
            if overlaps_x(box[1], box[3]) then
                in_x = true
                if overlaps_y(box[2], box[4]) then hits = hits + 1 end
            end
        end
        if hits == 0 then return "outside", in_x and "out_of_range_y" or "out_of_range_x" end
        if hits ~= #g.boxes then return "unknown", "action_rectangle_varies" end
    else
        return "unknown", "geometry_unknown"
    end
    return "inside", nil, effect.obstruction
end

local function selectable(attack, stance, mob, other)
    return other.object_id == mob.object_id
        or (attack.interchangeable and attack.interchangeable[other.object_id])
        or (attack.intervening and attack.intervening(stance, mob, other))
end

-- 选区重叠时只缓存同拍同脚点的挥击与投射几何。狩猎不限制原版替选，仍须避开近身挥击。
local function cached_candidates(attack, stance, mob, direction)
    local row = attack.scan_cache[direction][stance.x]
    if not row then return end
    local hits = row[stance.y]
    if hits == nil then return end
    if hits == false then return false, "projectile_melee_fallback_possible" end
    if attack.free_aim then return true end
    for _, other in ipairs(hits) do
        if not selectable(attack, stance, mob, other) then return false, "projectile_target_varies" end
    end
    return true
end

-- A physical skill can swing instead of shooting. With a complete scene, reject
-- any overlap with the ordinary swing boxes, and don't guess the native target
-- when different filters/orderings could choose another intersecting object.
local function physical_candidates_clear(attack, stance, mob, direction, scene, threats)
    local g = attack.effects[1].geometry
    if not scene or scene.monsters_complete ~= true then return nil, "projectile_scene_incomplete" end
    local cache = attack.scan_cache
    local row, hits
    if cache then
        local clear, why = cached_candidates(attack, stance, mob, direction)
        if clear ~= nil then return clear, why end
        local facing = cache[direction]
        row = facing[stance.x]
        if not row then row = {}; facing[stance.x] = row end
        hits = {}
    end
    local sign = direction == "left" and -1 or 1
    local varies = false
    for _, other in ipairs(threats or scene.mobs) do
        if other.active ~= false then
            local r = other.attack_rect
            if not is_rect(r) then return nil, "projectile_scene_rect_unknown" end
            local left, right = r.left - stance.x, r.right - stance.x
            if sign == -1 then left, right = -right, -left end
            local top, bottom = r.top - stance.y, r.bottom - stance.y
            for _, box in ipairs(g.melee_guard) do
                if left < box[3] and right > box[1] and top < box[4] and bottom > box[2] then
                    if row then row[stance.y] = false end
                    return false, "projectile_melee_fallback_possible"
                end
            end
            if right > 0 and left < g.far_x and (hits or other.object_id ~= mob.object_id)
                and spatial_overlap(attack, stance, other, direction) ~= "outside" then
                if attack.free_aim then
                    -- 可以误中其它怪，但不能把主目标没掉血当作该站位打不到。
                    attack.may_redirect = true
                elseif not other.object_id then
                    return false, "projectile_target_varies"
                elseif not selectable(attack, stance, mob, other) then
                    if not hits then return false, "projectile_target_varies" end
                    varies = true
                end
                if hits then hits[#hits + 1] = other end
            end
        end
    end
    if row then row[stance.y] = hits end
    if varies then return false, "projectile_target_varies" end
    return true
end

-- Use the union, not the intersection, to rule out unintended native targets.
function M.may_overlap(attack, stance, mob, direction)
    return spatial_overlap(attack, stance, mob, direction) ~= "outside"
end

function M.overlaps(attack, stance, rect, direction)
    return spatial_overlap(attack, stance, {attack_rect = rect}, direction) == "inside"
end

-- Evaluate the actual current stance; prospective spatial overlap does not clear terrain.
function M.evaluate(attack, stance, mob, direction, terrain_query, scene, threats)
    local status, reason, obstruction = spatial_overlap(attack, stance, mob, direction)
    if status ~= "inside" then
        if reason == "projectile_scan_varies" or reason == "action_rectangle_varies" then return "variable", reason end
        return status, reason
    end
    local g = attack.effects[1].geometry
    if g.melee_guard then
        local clear, why = physical_candidates_clear(attack, stance, mob, direction, scene, threats)
        if not clear then return clear == false and "variable" or "unknown", why end
        if not stance.attack_profile then return "unknown", "projectile_stance_unknown" end
    end
    if obstruction == "directed_terrain" then
        local terrain_clear
        if terrain_query and mob.object_id then
            if g.melee_guard then
                terrain_clear = terrain_query(attack.skill_id or 0, mob.object_id, direction, g.far_x)
            elseif attack.skill_id then
                terrain_clear = terrain_query(attack.skill_id, mob.object_id, direction)
            end
        end
        if terrain_clear == false then return "blocked", "terrain_blocked" end
        if terrain_clear ~= true then return "unknown", "terrain_clearance_unknown" end
    elseif obstruction ~= "ignore_terrain" then
        return "unknown", "obstruction_unknown"
    end
    return "inside"
end

-- Try the current facing first so that a bidirectional overlap doesn't force a turn.
function M.aim(attack, stance, mob, facing, terrain_query, scene, threats)
    local near = mob.x < stance.x and "left" or "right"
    local first = (facing == "left" or facing == "right") and facing or near
    local other = first == "left" and "right" or "left"
    local a, ar = M.evaluate(attack, stance, mob, first, terrain_query, scene, threats)
    if a == "inside" then return a, nil, first end
    local b, br = M.evaluate(attack, stance, mob, other, terrain_query, scene, threats)
    if b == "inside" then return b, nil, other end
    if a ~= "outside" then return a, ar end
    if b ~= "outside" then return b, br end
    if ar == "out_of_range_y" or br == "out_of_range_y" then return "outside", "out_of_range_y" end
    return a, ar
end

-- Search only the selected platform, with room for the walk controller's stopping tolerance.
function M.approach(attack, stance, mob, platform, scene, threats, max_distance, standable)
    local effect = attack.effects and attack.effects[1]
    if not effect or (effect.obstruction ~= "ignore_terrain" and effect.obstruction ~= "directed_terrain")
        or not is_rect(mob.attack_rect) or not platform or not platform.segments then return end
    local g = effect.geometry
    local reach = g.far_x or g.kind == "rectangle" and math.max(-g.min_x, g.max_x)
    if not reach then return end
    local tolerance, stride = 12, 12
    local target = mob.attack_rect
    local segments = platform.segments
    local best, best_distance
    for i = 1, #segments, 4 do
        local a, b, y1, y2 = segments[i], segments[i + 1], segments[i + 2], segments[i + 3]
        local left, right = math.max(a + tolerance, target.left - reach), math.min(b - tolerance, target.right + reach)
        if left <= right then
            local slope = (y2 - y1) / (b - a)
            local function keep(x)
                local distance = math.abs(x - stance.x)
                if (not stance.landings and distance <= tolerance) or (max_distance and distance > max_distance)
                    or (best_distance and distance >= best_distance) then return end
                local candidate = {x = x, y = y1 + (x - a) * slope,
                    magic_origin_is_caster = stance.magic_origin_is_caster}
                if standable and not standable(x, candidate.y, tolerance) then return end
                local facing = mob.x < x and "left" or "right"
                local function valid(point, direction)
                    if attack.scan_cache then
                        -- 投射带只覆盖身前。不能仅按脚点排除反向，受击框可能跨过站位。
                        if direction == "left" and target.left >= point.x
                            or direction == "right" and target.right <= point.x then return false end
                        local clear = cached_candidates(attack, point, mob, direction)
                        if clear ~= nil then
                            return clear and spatial_overlap(attack, point, mob, direction) == "inside"
                        end
                    end
                    return spatial_overlap(attack, point, mob, direction) == "inside"
                        and (not g.melee_guard or physical_candidates_clear(attack, point, mob, direction, scene, threats))
                end
                if not valid(candidate, facing) then
                    facing = facing == "left" and "right" or "left"
                    if not valid(candidate, facing) then return end
                end
                for _, offset in ipairs({-tolerance, tolerance}) do
                    local edge = {x = x + offset, y = candidate.y + offset * slope,
                        magic_origin_is_caster = candidate.magic_origin_is_caster}
                    if not valid(edge, facing) then return end
                end
                best, best_distance = candidate, distance
            end
            -- 规划中的到达点不是当前脚点。传送或落地后可能无需再走就能攻击，
            -- 尤其是只有很窄一段能覆盖高处受击框时，不能跳过入口附近的候选。
            if stance.landings then
                for _, landing in ipairs(stance.landings) do
                    if landing.x >= left and landing.x <= right then keep(landing.x) end
                end
            end
            keep(right)
            for x = left, right, stride do keep(x) end
        end
    end
    return best
end

return M
