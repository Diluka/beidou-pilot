-- 普通 Hunt 的原地多效果候选。沿用战斗执行体已筛出的主攻对象，不另开输入会话。
local arbitrate = require("lib.agent.arbitration").choose
local catalog = require("lib.agent.condition_catalog")
local capabilities = require("lib.combat.capabilities")
local prediction = require("lib.combat.prediction")
local protocol = require("lib.agent.protocol")
local observe = require("lib.observation.effects").observe
local band = require("lib.hunt.band")
local range = require("lib.hunt_range")
local skills = require("lib.combat.skills")
local opportunity = require("lib.combat.opportunity")
local M = {waiting = opportunity.waiting}

function M.path(env)
    if not env.controller then return env.context and env.context.condition_catalog end
    local workers = env.read(protocol.WORKERS_TOPIC)
    if workers and workers.session_id == env.controller then return workers.value.condition_catalog end
end

local function available(state, path)
    if not path then return state.effect_catalog end
    if state.effect_catalog == nil then state.effect_catalog = catalog.read(path) or false end
    return state.effect_catalog
end

-- 只缓存技能是否有独立的攻击和非攻击分支，不缓存等级、消耗、姿态或目标。
local function mixed(state, game, source)
    state.mixed = state.mixed or {}
    local found = {}
    for key, skill in pairs(game.character.skills) do
        local id = tonumber(key)
        if id and skill.level and skill.level > 0 then
            if state.mixed[id] == nil then
                local action = capabilities.inspect(game, id, source).action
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

-- 近身尝试只适用于已指定的现场对象，不能把试挥距离用作自动选场的几何。
function M.loadout(state, world, spec, character, path)
    local manual = spec.skill_id or spec.area_skill_id
    local menu = not manual and spec.object_ids and {}
    local loadout, reason = skills.loadout(world.character, world.inventory_info, spec, menu)
    if loadout or manual or not character or not character.skills_complete
        or not character.skills or not available(state, path) then return loadout, reason end
    local game = {character = character, inventory = world.inventory_info}
    -- 只有混合攻击可用时，给选场和走位提供已筛选的几何。该视图本身绝不能提交技能。
    for _, id in ipairs(mixed(state, game, state.effect_catalog)) do
        local cap = capabilities.inspect(game, id, state.effect_catalog)
        if cap.usable then
            for _, effect in ipairs(cap.action.effects) do
                if effect.kind == "damage" and effect.target_filter == "undead" then
                    local view = prediction.geometry(cap.action, effect)
                    view.projection_only, view.mob_count = true, 1
                    local targets = {}
                    for _, mob in ipairs(world.mobs or {}) do
                        if mob.undead == true then targets[#targets + 1] = mob end
                    end
                    world.mobs = targets
                    return {single = view}
                end
            end
        elseif cap.reason == "mp_insufficient" then reason = cap.reason end
    end
    if menu then return opportunity.close_loadout(game, state, reason, menu) end
    return nil, reason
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
            if not player.character_id then return end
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
    local result = prediction.predict(scene, {kind = "cast", capability = cap, facing = facing})
    if result.reason then return end
    local reserved
    for _, effect in ipairs(result.effects) do
        if effect.reserved then reserved = effect.reserved end
        if effect.kind == "damage" then
            -- 排除未知对象后只数符合条件的主攻机会；不拿人数上限当实收。
            local limit = effect.limit or effect.reserved_limit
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
                shot = {action = "skill", skill_id = cap.id, effects = cap.action.effects, may_redirect = true,
                    targets = rows, present = 1 + #scene.party, reserved = reserved, damage_limit = limit}}
        end
    end
end

local function candidates(ctx, state, source, list, facing, frame)
    local game, c = ctx.game, ctx.game.character
    local ids = mixed(state, game, source)
    if #ids == 0 then return end
    if game.dialog and game.dialog.dialog_open or game.shop and game.shop.open then return nil, "dialog_open" end
    local fact = observe(ctx)
    if not fact or not fact.monsters_complete or fact.actor ~= c.id then return end
    local scene = snapshot(ctx, fact)
    if not scene then return end
    local choices = {}
    for _, id in ipairs(ids) do
        local cap = capabilities.inspect(game, id, source)
        if cap.dispatch_reason == "restricted" then return nil, "restricted" end
        if cap.dispatchable then
            local option = candidate(scene, cap, list, facing, frame)
            if option then choices[#choices + 1] = option end
        end
    end
    if #choices > 0 then return choices end
end

-- 同拍的已到位投入只问原地能覆盖几只合法主攻怪；不发指令，不外传对象号。
function M.capacity(ctx, plan, request, list)
    if request.skill_id or request.area_skill_id or not plan.catalog then return 0 end
    local c = ctx.game.character
    if not c.skills or not c.skills_complete then return 0 end
    local facing = ctx.game.world and ctx.game.world.facing
    facing = type(facing) == "string" and facing:lower() or nil
    if facing ~= "left" and facing ~= "right" then return 0 end
    local frame = {actor_id = c.id, active = true, now = ctx.tick.time}
    local choices = candidates(ctx, plan, plan.catalog, list, facing, frame)
    local maximum = 0
    for _, option in ipairs(choices or {}) do maximum = math.max(maximum, option.count) end
    return maximum
end

function M.choose(state, env, task, list, shot, target, facing, can_attack)
    local ctx = env.context
    if task.skill_id or task.area_skill_id or not ctx or not ctx.game then return end
    local c = ctx.game.character
    if not c or not c.skills or not c.skills_complete then return end
    if not available(state, M.path(env)) then return end
    local frame = {actor_id = c.id, active = true, now = env.now}
    local choices, reason = candidates(ctx, state, state.effect_catalog, list, facing, frame)
    if not choices then return nil, reason end
    -- 原已验证的单攻只记当前能直接打的一个对象。没有人数上限不能推断没有攻击能力。
    can_attack = can_attack and not shot.projection_only
    if can_attack and state.try_original == target.object_id then return end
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
