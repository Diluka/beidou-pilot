-- @tick.gear 1
-- @tick.budget_ms 250
-- @tick.overrun skip
-- Managed by the client instance. This session never submits player actions.
local state_module = require("legacy.lib.state")
local map_heat = require("legacy.lib.map_heat")
local terrain = require("lib.terrain")
local mob_hp = require("legacy.lib.mob_hp")

local MAPS = "/work/bot/maps"
local MIN_KILLS, WINDOW_MS = 3, 30000
local unknown_attack = {attack_mode = "unclassified"}

-- One positive record must represent one monster killed with experience
-- credited to this character. Raw EXP changes (including quests/party gains)
-- and mobs leaving a scene are deliberately not inputs to this gate.
local function active_kill_window(rewards, map_id, generation)
    if not rewards or rewards.status ~= "ok" or rewards.source ~= "beidou_1_12_contributor_kill_reward"
        or rewards.map_id ~= map_id or rewards.scene_generation ~= generation then
        return false, "kill_rewards_unavailable"
    end
    local seen, count = {}, 0
    for _, kill in ipairs(rewards.kills) do
        if kill.experience > 0 and kill.age_ms >= 0 and kill.age_ms <= WINDOW_MS and not seen[kill.sequence] then
            seen[kill.sequence] = true
            count = count + 1
            if count >= MIN_KILLS then return true end
        end
    end
    return false, "awaiting_three_kills"
end

local function main(context)
    local state = context.state
    if not state.initialized then
        state.initialized = true
        if state_module.new().config.map_heat_enabled == 0 then return "done", "disabled" end
        state.heat = map_heat.new(MAPS)
    end
    local tick, game = context.tick, context.game
    local world, character = game.world, game.character
    local map_id, generation = world.map_id, world.scene_generation
    local ready = world.ready and map_id ~= nil and generation ~= nil
    local enabled, wait_reason, rewards
    if ready and character and character.hp and character.hp > 0 then
        rewards = game.combat_rewards
        enabled, wait_reason = active_kill_window(rewards, map_id, generation)
    else
        wait_reason = "actor_unavailable"
    end

    local changed = state.map_id ~= map_id or state.generation ~= generation or not ready
    if changed then
        state.map_id, state.generation = map_id, generation
        state.graph, state.visit, state.candidate, state.mob_hp = nil, nil, nil, nil
    end
    local previous_visit = state.visit
    local platform, key, target, hp_drop
    if enabled then
        local scene = context.scene
        local observed_terrain = scene and scene.terrain
        if not state.graph and observed_terrain and observed_terrain.status == "available" then
            state.graph = terrain.build(observed_terrain.navigation)
        end
        local graph = state.graph
        if graph then
            local tolerance = graph.model.stand_height
            if character.on_ground == true and character.x ~= nil and character.y ~= nil then
                platform = terrain.platform_at(graph, character.x, character.y, tolerance)
            end
            local hint = tick.heat_hint
            if platform then
                key = hint and hint.key or map_heat.context(context, unknown_attack, graph)
                if state.visit and state.visit.platform == platform then
                    state.candidate = nil
                elseif state.candidate == platform then
                    state.visit, state.candidate = {platform = platform}, nil
                else
                    state.candidate = platform
                end
            else
                state.candidate = nil
            end
            local dynamic = game.scene
            local selected, observed_drop = mob_hp.observe(context, {ready = ready, map_id = map_id,
                scene_generation = generation, mobs = dynamic and dynamic.monsters}, hint and hint.object_id, true)
            if selected and selected.active == true and selected.template_id and selected.x and selected.y then
                local target_platform = terrain.platform_at(graph, selected.x, selected.y, tolerance)
                if target_platform then
                    target = {object_id = selected.object_id, template_id = selected.template_id, platform = target_platform}
                    hp_drop = observed_drop
                end
            end
        end
    else
        state.visit, state.candidate, state.mob_hp = nil, nil, nil
    end
    local visit = state.visit
    local ok, reason = map_heat.observe(state.heat, {time = tick.time, wall = os.time(), overrun = tick.overrun,
        map_id = map_id, scene = generation, platform = platform, active = enabled and platform ~= nil,
        ended = state.was_enabled and (changed or not enabled or previous_visit and previous_visit ~= visit),
        visit = visit and visit.platform == platform and visit or nil,
        key = key, level = character and character.level, exp = enabled and rewards.total_experience or nil,
        target = target, hp_drop = hp_drop})
    state.was_enabled = enabled
    if not ok and (not state.last_error_at or tick.time - state.last_error_at >= 10) then
        state.last_error_at = tick.time
        game.log("map_heat/error: " .. tostring(reason))
    end
    if not enabled then return "waiting", wait_reason end
    if not key then return "waiting", "standing_context_unavailable" end
    return "collecting"
end

return {main = main, context = {}}
