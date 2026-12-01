-- Attack geometry is distinct from navigation safety and native cast admission.
local skill_range = require("lib.skill_range")
local M = {}

function M.resolve(config, character, inventory)
    local mode = config.attack_mode or "melee"
    if mode ~= "melee" and mode ~= "ranged" and mode ~= "skill" then
        return {status = "unknown", reason = "attack_mode_unknown"}
    end
    local skill_id, mp_cost = tonumber(config.attack_skill_id), tonumber(config.skill_mp_cost) or 10
    if mode == "skill" then
        if not skill_id or skill_id <= 0 then return {status = "unknown", reason = "skill_id_unknown"} end
        if character.mp == nil then return {status = "unknown", reason = "mp_unknown"} end
    end
    local use_skill = mode == "skill" and character.mp >= mp_cost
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
    local learned = use_skill and skills and skills[tostring(skill_id)]
    return skill_range.resolve({
        action = use_skill and "skill" or "attack", skill_id = use_skill and skill_id or nil,
        level = learned and learned.level or nil, weapon = weapon, job = character.job,
        passives = skills, passives_complete = character.skills_complete,
    })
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
        -- The native scanner can traverse either way between the two endpoints.
        -- A known far_x alone is not a hard outer boundary for physical attacks.
        if not g.far_x or not g.near_x or g.near_x > g.far_x then return "unknown", "projectile_bounds_unknown" end
        if left >= g.far_x or right <= g.near_x then return "outside", "out_of_range_x" end
        local intersects = false
        for x = g.near_x, g.far_x - 1, g.band_width do
            if overlaps_x(x, math.min(x + g.band_width, g.far_x)) then
                local half_height = x // g.half_height.divisor
                if half_height > 0 and overlaps_y(g.center_y - half_height, g.center_y + half_height) then
                    intersects = true
                    break
                end
            end
        end
        if not intersects then return "outside", "out_of_range_y" end
    elseif g.kind == "rectangle" then
        if not overlaps_x(g.min_x, g.max_x) then return "outside", "out_of_range_x" end
        if not overlaps_y(g.min_y, g.max_y) then return "outside", "out_of_range_y" end
    elseif g.kind == "action_rectangle" then
        return "unknown", "action_rect_unknown"
    else
        return "unknown", "geometry_unknown"
    end
    return "inside", nil, effect.obstruction
end

-- Evaluate the actual current stance; prospective spatial overlap does not clear terrain.
function M.evaluate(attack, stance, mob, direction, terrain_query)
    local status, reason, obstruction = spatial_overlap(attack, stance, mob, direction)
    if status ~= "inside" then return status, reason end
    if obstruction == "directed_terrain" then
        local terrain_clear
        if terrain_query and attack.skill_id and mob.object_id then
            terrain_clear = terrain_query(attack.skill_id, mob.object_id, direction)
        end
        if terrain_clear == false then return "blocked", "terrain_blocked" end
        if terrain_clear ~= true then return "unknown", "terrain_clearance_unknown" end
    elseif obstruction ~= "ignore_terrain" then
        return "unknown", "obstruction_unknown"
    end
    return "inside"
end

-- Try the current facing first so that a bidirectional overlap doesn't force a turn.
function M.aim(attack, stance, mob, facing, terrain_query)
    local near = mob.x < stance.x and "left" or "right"
    local first = (facing == "left" or facing == "right") and facing or near
    local other = first == "left" and "right" or "left"
    local a, ar = M.evaluate(attack, stance, mob, first, terrain_query)
    if a == "inside" then return a, nil, first end
    local b, br = M.evaluate(attack, stance, mob, other, terrain_query)
    if b == "inside" then return b, nil, other end
    if a == "unknown" or a == "blocked" then return a, ar end
    if b == "unknown" or b == "blocked" then return b, br end
    if ar == "out_of_range_y" or br == "out_of_range_y" then return "outside", "out_of_range_y" end
    return a, ar
end

-- Search only the selected platform, with room for the walk controller's stopping tolerance.
function M.approach(attack, stance, mob, platform)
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
                if distance <= tolerance or (best_distance and distance >= best_distance) then return end
                local candidate = {x = x, y = y1 + (x - a) * slope,
                    magic_origin_is_caster = stance.magic_origin_is_caster}
                local facing = mob.x < x and "left" or "right"
                if spatial_overlap(attack, candidate, mob, facing) ~= "inside" then
                    facing = facing == "left" and "right" or "left"
                    if spatial_overlap(attack, candidate, mob, facing) ~= "inside" then return end
                end
                for _, offset in ipairs({-tolerance, tolerance}) do
                    local edge = {x = x + offset, y = candidate.y + offset * slope,
                        magic_origin_is_caster = candidate.magic_origin_is_caster}
                    if spatial_overlap(attack, edge, mob, facing) ~= "inside" then return end
                end
                best, best_distance = candidate, distance
            end
            keep(right)
            for x = left, right, stride do keep(x) end
        end
    end
    return best
end

return M
