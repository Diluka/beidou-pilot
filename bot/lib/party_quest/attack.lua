-- 各组队任务负责候选、撤旧攻击和接近。原地能打的目标不要求和角色站在同一个平台。
local skills = require("lib.combat.skills")
local capabilities = require("lib.combat.capabilities")
local focus = require("lib.combat.focus")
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

local function close(c, mob)
    return math.abs(mob.x - c.x) <= 73 and math.abs(mob.y - c.y) < 54
end

-- 只供关卡比较同台近身与远处掉落；没有动作框的近战不能借此跨台或放宽出手条件。
function M.swing(ctx, s, q, mob, here)
    local g, c = ctx.game, ctx.game.character
    if not g.scene.monsters_complete or not close(c, mob) then return end
    local facing = g.world.facing and g.world.facing:lower()
    if facing ~= "left" and facing ~= "right" then return nil, true end
    local menu = {}
    local shot, reason = skills.choose(c, g.inventory, nil, menu)
    if shot or reason ~= "skill_range_unverified" then return nil, waiting[reason] end
    local skill, why = swing(g, q.catalog, menu, s.attack and s.attack.verified_weapon)
    if not skill then return nil, waiting[why] end
    if s.focus and #here > 1 then
        local choices, best = {}, nil
        for _, candidate in ipairs(here) do
            if close(c, candidate.mob) then
                local row = {mob = candidate.mob, distance = candidate.distance, ready = true}
                choices[#choices + 1] = row
                if candidate.mob == mob then best = row end
            end
        end
        mob = focus.pick(s.focus, choices, best).mob
    end
    return {mob = mob, face = mob.x < c.x and "left" or "right", swing = skill}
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
            local edge = turn and (face == "left" and c.x < floor.from + margin
                or face == "right" and c.x > floor.to - margin)
            local row = {mob = mob, shot = shot, face = face, distance = dx, ready = true}
            if not edge and (not turn or c.action_idle) then ready[#ready + 1] = row end
            if (not edge or candidate.here) and (not best or priority < rank or priority == rank and dx < best.distance) then
                best, rank = row, priority
            end
        end
    end
    best = focus.pick(view, ready, best)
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
    if ready and ready.swing then
        direction, skill = ready.face, ready.swing
    elseif ready then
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
        if not close(c, mob) then return false end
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
    if ok and direction == facing then focus.commit(ctx, s.focus, mob) end
    return ok or nil, why, ok and direction == facing
end

return M
