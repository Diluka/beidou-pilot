-- 普通 Hunt 的原地多效果候选。沿用战斗执行体已筛出的主攻对象，不另开输入会话。
local arbitrate = require("lib.agent.arbitration").choose
local catalog = require("lib.agent.condition_catalog")
local capabilities = require("lib.combat.capabilities")
local predict = require("lib.combat.prediction").predict
local observe = require("lib.observation.effects").observe
local band = require("lib.hunt.band")
local effects = require("lib.skill_effects")
local range = require("lib.hunt_range")
local M = {}

-- 只缓存技能是否有独立的攻击和非攻击分支，不缓存等级、消耗、姿态或目标。
local function mixed(state, game)
    state.mixed = state.mixed or {}
    local found = {}
    for key, skill in pairs(game.character.skills) do
        local id = tonumber(key)
        if id and skill.level and skill.level > 0 then
            if state.mixed[id] == nil then
                local action = capabilities.inspect(game, id, state.effect_catalog).action
                local attack, other = false, false
                for _, effect in ipairs(action and action.effects or {}) do
                    if effect.kind == "damage" then attack = true else other = true end
                end
                state.mixed[id] = attack and other
            end
            if state.mixed[id] then found[#found + 1] = id end
        end
    end
    return found
end

local function snapshot(ctx, fact)
    local c, scene = ctx.game.character, ctx.game.scene
    local actor = {kind = "self", id = c.id, hp = c.hp, max_hp = c.max_hp, x = c.x, y = c.y,
        magic_origin_is_caster = c.magic_origin_is_caster, states = fact.states}
    local team = band.party(c)
    if team.party_status == "unknown" then return end
    local party = {}
    if team.party_status == "joined" then
        if not scene.players_complete or not scene.players then return end
        local members = {}
        for _, id in ipairs(team.party_member_ids) do members[id] = true end
        for _, player in ipairs(scene.players) do
            if members[player.character_id] and player.character_id ~= c.id then
                party[#party + 1] = {kind = "party", id = player.character_id, present = true, x = player.x, y = player.y}
            end
        end
    end
    return {actor = actor, party = party, party_complete = true, mobs = fact.mobs, monsters_complete = true}
end

-- 不知道队友姿态时按最多可能占用的人数预留名额，不把他们当作有恢复收益。
-- 作用框里可以有其他怪；只有原主攻列表中的合法对象能让一次攻击成立。
local function candidate(scene, cap, list, facing, frame)
    local result = predict(scene, {kind = "cast", capability = cap, facing = facing})
    if result.reason then return end
    for _, effect in ipairs(result.effects) do
        if effect.kind == "damage" then
            -- 排除未知对象后只数符合条件的主攻机会；不拿人数上限当实收。
            local limit = effect.limit
            if not limit and effect.uncertain == "recipient_count_unknown" then
                limit = effects.monster_limit(cap.action, 1 + #scene.party)
            end
            if not limit or limit < 1 then return end
            local inside, rows, first = {}, {}, nil
            for _, row in ipairs(effect.targets) do
                if row.status == "inside" then inside[row.object_id] = row end
            end
            for _, mob in ipairs(list) do
                local row = inside[mob.object_id]
                if row then
                    rows[#rows + 1] = row
                    first = first or mob
                end
            end
            if not first then return end
            effect.targets, effect.max_targets = rows, math.min(limit, #rows)
            return {id = tostring(cap.id), frame = frame, slots = {"skill"}, prediction = result,
                safe = true, feasible = true, permitted = true, target = first, count = effect.max_targets,
                shot = {action = "skill", skill_id = cap.id, effects = cap.action.effects, may_redirect = true}}
        end
    end
end

function M.choose(state, env, task, list, shot, target, facing, can_attack)
    local ctx = env.context
    if task.skill_id or task.area_skill_id or not ctx or not ctx.game then return end
    local game, c = ctx.game, ctx.game.character
    if not c or not c.skills or not c.skills_complete then return end
    if state.effect_catalog == nil then
        state.effect_catalog = catalog.read(ctx.state and ctx.state.condition_catalog) or false
    end
    if not state.effect_catalog or not state.effect_catalog.undead then return end
    local ids = mixed(state, game)
    if #ids == 0 then return end
    if game.dialog and game.dialog.dialog_open or game.shop and game.shop.open then return nil, "dialog_open" end
    local fact = observe(ctx, state.effect_catalog)
    if not fact or not fact.monsters_complete or fact.actor ~= c.id then return end
    local scene = snapshot(ctx, fact)
    if not scene then return end
    local frame = {actor_id = c.id, active = true, now = env.now}
    local choices = {}
    for _, id in ipairs(ids) do
        local cap = capabilities.inspect(game, id, state.effect_catalog, nil, state.hp_floor)
        if cap.dispatch_reason == "restricted" then return nil, "restricted" end
        if cap.dispatchable then
            local option = candidate(scene, cap, list, facing, frame)
            if option then choices[#choices + 1] = option end
        end
    end
    if #choices == 0 then return end
    -- 原已验证的单攻只记当前能直接打的一个对象。没有人数上限不能推断没有攻击能力。
    if can_attack then
        local damage = {kind = "damage", max_targets = 1, targets = {{object_id = target.object_id, status = "inside"}}}
        if (shot.mob_count or 1) > 1 then
            for _, mob in ipairs(list) do
                if damage.max_targets >= shot.mob_count then break end
                if mob.object_id ~= target.object_id and range.evaluate(shot, c, mob, facing) == "inside" then
                    damage.targets[#damage.targets + 1] = {object_id = mob.object_id, status = "inside"}
                    damage.max_targets = damage.max_targets + 1
                end
            end
        end
        choices[#choices + 1] = {id = "original", frame = frame, slots = {"skill"}, safe = true, feasible = true,
            permitted = true, prediction = {effects = {damage}, cost = {mp = shot.mp_cost, hp = shot.hp_cost, travel_ms = 0}}}
        frame.current = {original = true}
    end
    local plan = arbitrate(frame, choices)
    local selected = plan.selected[1]
    if selected and selected.shot then
        selected.shot.coverage = selected.count
        selected.shot.basis = can_attack and plan.rows.original.basis or "in_range"
        return selected
    end
end

return M
