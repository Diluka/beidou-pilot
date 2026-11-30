-- @tick.gear 3
-- @tick.budget_ms 100
--
-- 执行一个已开始任务的怪物狩猎和掉落拾取步骤。任务接取、跨图导航、目标进度、
-- NPC 交付和未知结果防重放由外部任务编排器负责；本脚本不运行 resident，因此不会自动分配 AP/SP。

local combat = require("lib.combat")
local defaults = require("defaults")
local hunt = require("lib.hunt")
local loot = require("lib.loot")
local move = require("lib.move")
local sustain = require("lib.sustain")
local terrain = require("lib.terrain")
local world_module = require("lib.world")

local function read_values(path)
    local values = {}
    local file = io.open(path, "r")
    if not file then return nil end
    for line in file:lines() do
        local key, value = line:match("^([%w_]+)=(.*)$")
        if key then values[key] = value end
    end
    file:close()
    return values
end

local function task_definition(root)
    local values = read_values(root .. "/quest.conf")
    if not values then return nil end
    local ids = {}
    for value in string.gmatch(values.mob_ids or "", "[^,]+") do
        local id = tonumber(value)
        if id then ids[id] = true end
    end
    local item_targets = {}
    for item_id, count in string.gmatch(values.item_targets or "", "(%d+):(%d+)") do
        item_id, count = tonumber(item_id), tonumber(count)
        if item_id and count and item_id > 0 and count > 0 then item_targets[item_id] = count end
    end
    local quest_id, count = tonumber(values.quest_id), tonumber(values.count)
    if not quest_id or not count or count <= 0 or next(ids) == nil then return nil end
    return {
        quest_id = quest_id,
        count = count,
        mob_ids = ids,
        item_targets = item_targets,
        seconds = tonumber(values.seconds) or 240,
        heal_item = tonumber(values.heal_item),
        external_state = values.external_state == "1",
        stop_path = root .. "/quest.stop",
    }
end

local function bot_config(root)
    local config = {}
    for key, value in pairs(defaults) do config[key] = value end
    for key, value in pairs(read_values(root .. "/config.conf") or {}) do
        if type(defaults[key]) == "string" then
            config[key] = value
        elseif type(defaults[key]) == "number" then
            local parsed = tonumber(value)
            if parsed ~= nil then config[key] = parsed end
        end
    end
    return config
end

local function stop_player(context, mover)
    if context.state.combat then
        combat.step(context, nil, nil, mover)
    else
        if mover and mover.status == "running" then move.stop(mover) end
        context.game.player.move(nil)
        context.game.player.skill(nil)
    end
end

local function finish(context, state, status, reason)
    stop_player(context, state.mover)
    context.game.log(string.format("quest %s reason=%s", status, reason))
    return status, reason
end

local function quantity(world, item_id)
    if not item_id or item_id <= 0 then return 0 end
    local total = 0
    for _, item in ipairs(world.inventory or {}) do
        if item.item_id == item_id then total = total + (item.quantity or 0) end
    end
    return total
end

local function progress_record(context, quest_id)
    for _, record in ipairs(context.game.quests or {}) do
        if record.quest_id == quest_id then return record end
    end
    return nil
end

local function annotate_platforms(graph, world)
    if world.character then
        world.character.platform = terrain.platform_at(graph, world.character.x, world.character.y, graph.model.stand_height)
    end
    for _, mob in ipairs(world.mobs or {}) do
        mob.platform = terrain.platform_at(graph, mob.x, mob.y, graph.model.stand_height)
    end
    for _, drop in ipairs(world.drops or {}) do
        drop.platform = terrain.platform_at(graph, drop.x, drop.y, graph.model.stand_height)
    end
end

local function main(context)
    local state = context.state
    local root = state.bot_root or "/work/bot"
    if not state.quest then state.quest = task_definition(root) end
    if not state.quest then return finish(context, state, "failed", "invalid_config") end
    state.quest.item_targets = state.quest.item_targets or {}
    if not state.bot then state.bot = {mode = "hunt", config = bot_config(root)} end
    state.bot.mode = "hunt"
    local config = state.bot.config
    if state.quest.heal_item then config.hp_item = state.quest.heal_item end
    state.sustain = state.sustain or {}
    state.sustain.config = {
        hp_item = tonumber(config.hp_item) or 0,
        mp_item = tonumber(config.mp_item) or 0,
    }
    if config.attack_mode ~= "melee" and config.attack_mode ~= "ranged" and config.attack_mode ~= "skill" then
        return finish(context, state, "failed", "attack_mode_unsupported")
    end
    if config.attack_mode == "skill" and (not tonumber(config.attack_skill_id) or config.attack_skill_id <= 0) then
        return finish(context, state, "failed", "profession_skill_required")
    end

    local progress
    if not state.quest.external_state then
        if type(context.game.quests) ~= "table" then
            return finish(context, state, "failed", "quest_progress_unknown")
        end
        local record = progress_record(context, state.quest.quest_id)
        if not record then return finish(context, state, "failed", "quest_state_missing") end
        if record.state == "completed" then return finish(context, state, "done", "quest_completed") end
        if record.state ~= "started" or type(record.progress) ~= "string" or not record.progress:match("^%d+$") then
            return finish(context, state, "failed", "quest_progress_unknown")
        end
        progress = tonumber(record.progress)
        if progress >= state.quest.count then return finish(context, state, "done", "objective_complete") end
    end

    local world = world_module.observe(context)
    if not world.ready or not world.character or type(world.mobs) ~= "table" then
        return finish(context, state, "failed", "observation_unavailable")
    end
    if world.character.hp == 0 then
        stop_player(context, state.mover)
        if not state.dead_seen_at then
            state.dead_seen_at = world.now
            return nil
        end
        if world.now - state.dead_seen_at >= 1 then return finish(context, state, "failed", "player_dead") end
        return nil
    end
    state.dead_seen_at = nil
    if next(state.quest.item_targets) ~= nil then
        local complete = true
        for item_id, required in pairs(state.quest.item_targets) do
            if quantity(world, item_id) < required then
                complete = false
                break
            end
        end
        if complete then return finish(context, state, "done", "item_objectives_complete") end
    end
    if not state.started_at then state.started_at = world.now end
    if not state.quest.external_state and world.now - state.started_at >= state.quest.seconds then
        return finish(context, state, "failed", "time_limit")
    end
    if not state.graph or state.scene_generation ~= world.scene_generation then
        if state.combat then stop_player(context, state.mover) end
        local graph, reason = terrain.build(context.scene and context.scene.terrain and context.scene.terrain.navigation)
        if not graph then return finish(context, state, "failed", reason or "terrain_unavailable") end
        state.graph = graph
        state.scene_generation = world.scene_generation
        state.mover, state.target = move.new(state.graph), nil
        state.loot_target, state.loot_mover = nil, nil
    end
    annotate_platforms(state.graph, world)
    if state.quest.stop_path then
        local stop = io.open(state.quest.stop_path, "r")
        if stop then
            stop:close()
            stop_player(context, state.mover)
            state.mover, state.target = move.new(state.graph), nil
            state.loot_target, state.loot_mover = nil, nil
            if world.character.on_ground == true and world.character.platform then
                return finish(context, state, "done", "external_stop")
            end
            return nil
        end
    end
    if world.character.on_ground == false and state.combat and state.combat.perch and not state.combat.star_jump then
        if state.mover.status == "running" then
            move.step(state.mover, context, world)
        else
            combat.step(context, world, nil, state.mover)
            state.target = nil
        end
        return nil
    end
    if not world.character.platform and not (state.combat and state.combat.star_jump) then
        if state.combat and state.combat.pulse_at then
            context.game.player.skill(nil)
            state.combat.pulse_at = nil
        end
        if state.mover and state.mover.status == "running" then
            hunt.step(context, world, state.graph, state.mover)
            return nil
        end
        if world.character.on_ground == false then
            if state.combat then stop_player(context, state.mover) end
            return nil
        end
        return finish(context, state, "failed", "player_platform_unknown")
    end

    local hp_ratio = world.character.max_hp and world.character.max_hp > 0
        and world.character.hp / world.character.max_hp or nil
    if hp_ratio and hp_ratio * 100 < config.pot_hp
        and quantity(world, tonumber(config.hp_item)) == 0 then
        return finish(context, state, "failed", "low_supply_hp")
    end
    local mp_ratio = world.character.max_mp and world.character.max_mp > 0
        and world.character.mp / world.character.max_mp or nil
    local needs_mp = config.attack_mode == "skill" and mp_ratio and mp_ratio * 100 < config.pot_mp
    if needs_mp and quantity(world, tonumber(config.mp_item)) == 0 then
        return finish(context, state, "failed", "low_supply_mp")
    end
    local needs_sustain = hp_ratio and hp_ratio * 100 < config.pot_hp or needs_mp
    if needs_sustain then
        stop_player(context, state.mover)
        state.mover, state.target = move.new(state.graph), nil
        state.loot_target, state.loot_mover = nil, nil
    end
    if sustain.step(context, world) then return nil end
    if config.attack_mode == "skill" and world.character.mp < (tonumber(config.skill_mp_cost) or 0) then
        return finish(context, state, "failed", "skill_mp_unavailable")
    end

    local targets = {}
    for _, mob in ipairs(world.mobs) do
        if state.quest.mob_ids[mob.template_id] then targets[#targets + 1] = mob end
    end
    local quest_world = {}
    for key, value in pairs(world) do quest_world[key] = value end
    quest_world.mobs = targets

    local previous = state.target
    local target, perch
    if state.combat and state.combat.star_jump then
        target = state.combat.star_jump.target
    else
        target, perch = combat.select(quest_world, {
            hunt = true, config = config, graph = state.graph, context = context, threats = world.mobs,
        })
    end
    state.target = target
    if target and not previous and state.mover.status == "running" then
        move.stop(state.mover)
        if not perch then return nil end
    end
    if target then
        local status, reason = combat.step(context, quest_world, target, state.mover, {perch = perch, threats = world.mobs})
        if status == "done" then
            state.target = nil
            return nil
        end
        if status == "failed" then
            state.target = nil
            if type(reason) == "string" and reason:match("^combat_action_") then
                return finish(context, state, "failed", reason)
            end
            return nil
        end
        return nil
    end

    local drop, drop_reason = loot.select(world, {
        context = context, graph = state.graph, radius = config.loot_radius,
        abandoned = state.loot_abandoned,
    })
    if drop then
        if state.mover.status == "running" then
            move.stop(state.mover)
            return nil
        end
        if not state.loot_mover then state.loot_mover = move.new(state.graph) end
        local status = loot.step(context, world, drop, state.loot_mover)
        if status == "failed" or status == "done" then state.loot_mover = nil end
        return nil
    end
    if drop_reason and drop_reason ~= "unsafe" and drop_reason ~= "owner_near" then
        context.game.log("quest loot skipped reason=" .. tostring(drop_reason))
    end
    if state.loot_mover and state.loot_mover.status == "running" then
        move.stop(state.loot_mover)
        state.loot_mover = nil
        return nil
    end
    hunt.step(context, quest_world, state.graph, state.mover)
    return nil
end
