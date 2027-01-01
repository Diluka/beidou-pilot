-- 只读机会查询：比较当前能打的目标、站位和其他任务的代价，不写动作槽。
local skills = require("lib.combat.skills")
local capabilities = require("lib.combat.capabilities")
local focus = require("lib.combat.focus")
local range = require("lib.hunt_range")
local ammo = require("lib.ammo")
local supplies = require("lib.supply.plan")
local ranges = require("lib.skill_range")
local M = {}

local waiting = {
    posture_busy = true,
    posture_unknown = true,
    profile_pending = true,
    inventory_unknown = true,
    buffs_unknown = true,
    restricted = true,
}
M.waiting = waiting

-- 有些近战武器没有原版动作框。只接受选技菜单中已核实的单体挥击，
-- 再核对职业、装备、等级消耗与施放窗口。副本实跑的近身距离只用于尝试，不证明命中。
local function swing(game, catalog, menu, verified_weapon)
    for _, option in ipairs(menu) do
        if option.kind == "single" and option.unavailable_reason == "skill_range_unverified" then
            local cap = capabilities.inspect(game, option.id, catalog)
            if not cap.action then return nil, cap.reason end
            local effect = cap.action.effects[1]
            if effect and effect.evidence == "melee_action_rectangle" then
                if verified_weapon and verified_weapon == cap.weapon then return nil, "profile_pending" end
                if cap.dispatch_reason ~= "skill_range_unverified" then return nil, cap.dispatch_reason end
                return option.id
            end
        end
    end
    return nil, "skill_range_unverified"
end

local function close(c, mob) return math.abs(mob.x - c.x) <= 73 and math.abs(mob.y - c.y) < 54 end

-- 只供关卡比较同台近身与远处掉落；没有动作框的近战不能借此跨台或放宽出手条件。
function M.swing(ctx, s, q, mob, here)
    local g, c = ctx.game, ctx.game.character
    if not g.scene.monsters_complete or not close(c, mob) then return end
    local facing = g.world.facing and g.world.facing:lower()
    if facing ~= "left" and facing ~= "right" then return nil, true end
    local menu = {}
    local shot, reason = skills.choose(c, g.inventory, nil, menu)
    if shot or reason ~= "skill_range_unverified" then return nil, waiting[reason] end
    local skill, why = swing(g, q.catalog, menu, q.verified_weapon)
    if not skill then return nil, waiting[why] end
    if s.focus and #here > 1 then
        local choices, best = {}, nil
        for _, candidate in ipairs(here) do
            if close(c, candidate.mob) then
                local row = { mob = candidate.mob, distance = candidate.distance, ready = true }
                choices[#choices + 1] = row
                if candidate.mob == mob then best = row end
            end
        end
        mob = focus.pick(s.focus, choices, best).mob
    end
    return { mob = mob, face = mob.x < c.x and "left" or "right", swing = skill }
end

-- 离台前用当前站位实查，不拿接近点、未知动作框或可能切为近挥的弹道作出手依据。
-- 先按朝向、距离保留原选择，协作只比较已经核实的窗口。结果仅限本拍消费。
function M.ready(ctx, candidates, floor, margin, view)
    local g = ctx.game
    local c, scene = g.character, g.scene
    local facing = g.world.facing and g.world.facing:lower()
    if not scene.monsters_complete or (facing ~= "left" and facing ~= "right") then return nil, true end
    if not candidates[1] then return end
    local shot, reason = skills.choose(c, g.inventory)
    if not shot then return nil, waiting[reason] or c.action_idle == false or reason == "skill_range_unverified" end
    local best, rank, uncertain
    local ready = {}
    for _, candidate in ipairs(candidates) do
        local mob = candidate.mob
        local status, _, face = range.aim(shot, c, mob, facing, g.attack_terrain, scene, scene.monsters)
        if status == "unknown" and not candidate.here then
            uncertain = true
        elseif status == "inside" then
            local turn = face ~= facing
            local priority = turn and 1 or 0
            local dx = math.abs(mob.x - c.x)
            local edge = turn
                and (face == "left" and c.x < floor.from + margin or face == "right" and c.x > floor.to - margin)
            local row = { mob = mob, shot = shot, face = face, distance = dx, ready = true }
            if not edge and (not turn or c.action_idle) then ready[#ready + 1] = row end
            if
                (not edge or candidate.here)
                and (not best or priority < rank or priority == rank and dx < best.distance)
            then
                best, rank = row, priority
            end
        end
    end
    best = focus.pick(view, ready, best)
    return best, uncertain
end

-- 缺少攻击技时检查普攻条件，缺蓝、禁用、主手空缺或弹药不足不改用其他动作。
function M.basic(c, inventory, reason)
    if
        reason ~= "no_attack_skill"
        and reason ~= "skill_resource_unavailable"
        and reason ~= "skill_range_unverified"
    then
        return false
    end
    if not c.job or c.job % 1000 // 100 == 2 then return false end
    if not inventory or inventory.status ~= "ok" or not inventory.checksums_valid then return false end
    local weapon
    for _, item in ipairs(inventory.equipped or {}) do
        if item.slot == -11 then weapon = item.item_id end
    end
    if not weapon or weapon == 0 then return false end
    local family = supplies.ammo_family(weapon)
    if not family then
        local effect = ranges.resolve({ action = "attack", weapon = weapon }).effects[1]
        return effect ~= nil and effect.evidence == "melee_action_rectangle"
    end
    if family == 0 then return false end
    local divisor = (family == 207 or family == 233) and 10000 or 1000
    for _, item in ipairs(inventory.items or {}) do
        if item.item_id // divisor == family and (item.quantity or 0) > 0 and ammo.usable(c.level, item.item_id) then
            return true
        end
    end
    return false
end

function M.close_loadout(game, state, reason, menu)
    local pending = skills.pending_weapon(game.character, game.inventory, state.verified_weapon, reason)
    if pending then return nil, pending end
    local id
    if reason == "skill_range_unverified" then
        local why
        id, why = swing(game, state.effect_catalog, menu, state.verified_weapon)
        if why and why ~= "skill_range_unverified" then return nil, why end
    end
    if not id and not M.basic(game.character, game.inventory, reason) then return nil, reason end
    local shot = range.query(id, game.character, game.inventory)
    if not shot.effects[1] then return nil, reason end
    shot.close_only = id and 73 or 36
    return { single = shot }
end

return M
