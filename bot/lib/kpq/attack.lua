-- 关卡负责候选、撤旧攻击和接近。原地能打的目标不要求和角色站在同一个平台。
local skills = require("lib.combat.skills")
local capabilities = require("lib.combat.capabilities")
local range = require("lib.hunt_range")
local terrain = require("lib.terrain")
local M = {}

local waiting = {
    posture_busy = true, posture_unknown = true, profile_pending = true,
    inventory_unknown = true, buffs_unknown = true, restricted = true,
}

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

-- 离台前用当前站位实查，不拿接近点、未知动作框或可能切为近挥的弹道作出手依据。
-- 先保留脚下能打的目标，再选隔台机会；同等条件优先不用转身。结果仅限本拍消费。
function M.ready(ctx, candidates, floor, margin)
    local g = ctx.game
    local c, scene = g.character, g.scene
    local facing = g.world.facing and g.world.facing:lower()
    if not scene.monsters_complete or (facing ~= "left" and facing ~= "right") then return nil, true end
    if not candidates[1] then return end
    local shot = skills.choose(c, g.inventory)
    if not shot then return end
    local best, rank, distance, uncertain
    for _, candidate in ipairs(candidates) do
        local mob = candidate.mob
        local status, _, face = range.aim(shot, c, mob, facing, g.attack_terrain, scene, scene.monsters)
        if status == "unknown" and not candidate.here then
            uncertain = true
        elseif status == "inside" then
            local turn = face ~= facing
            local priority = (candidate.here and 0 or 2) + (turn and 1 or 0)
            local dx = math.abs(mob.x - c.x)
            local edge = turn and not candidate.here and (face == "left" and c.x < floor.from + margin
                or face == "right" and c.x > floor.to - margin)
            if not edge and (not best or priority < rank or priority == rank and dx < distance) then
                best, rank, distance = {mob = mob, shot = shot, face = face}, priority, dx
            end
        end
    end
    return best, uncertain
end

function M.step(ctx, s, q, mob, ready)
    if q.hold then return true end
    local game = ctx.game
    local c, p, scene = game.character, game.player, game.scene
    p.move(nil)
    if not c.on_ground or c.on_rope then return true end
    local facing = game.world.facing and game.world.facing:lower()
    if facing ~= "left" and facing ~= "right" then return true end

    s.attack = s.attack or {}
    local menu, shot, reason
    if not ready then
        menu = {}
        shot, reason = skills.choose(c, game.inventory, nil, menu)
    end
    local direction, skill
    if ready then
        s.attack.verified_weapon = ready.shot.weapon_id
        direction, skill = ready.face, ready.shot.skill_id
    elseif shot then
        s.attack.verified_weapon = shot.weapon_id
        skill = shot.skill_id
        local status, _, face = range.aim(shot, c, mob, facing, game.attack_terrain, scene, scene.monsters)
        if status == "unknown" then return true end
        if status == "blocked" then return false end
        if status ~= "inside" then
            -- 向怪靠拢会让贴身盲区更糟。只在脚下平台能找到可靠退位时自行让开。
            local nav = ctx.scene.terrain.navigation
            local here = nav and terrain.platform_at(nav, c.x, c.y, nav.model.stand_height)
            local point = here and range.approach(shot, c, mob, nav.platforms[here], scene, scene.monsters)
            if not point or math.abs(point.x - mob.x) <= math.abs(c.x - mob.x) then return false end
            local ok, why = p.move(point.x < c.x and "left" or "right")
            return ok or nil, why
        end
        direction = face
    else
        if reason == "skill_range_unverified" then
            skill, reason = swing(game, q.catalog, menu, s.attack.verified_weapon)
        end
        if not skill then
            if waiting[reason] or not skills.stop_reason(ctx.state.bot_root, reason) then return true end
            return nil, reason
        end
        if math.abs(mob.x - c.x) > 73 or math.abs(mob.y - c.y) >= 54 then return false end
        direction = mob.x < c.x and "left" or "right"
    end

    local ok, why
    if direction ~= facing then
        ok, why = p.move(direction)
    elseif skill then
        ok, why = p.skill(skill)
    else
        ok, why = p.attack()
    end
    return ok or nil, why, ok and direction == facing
end

return M
