-- @tick.gear 1
-- @tick.budget_instructions 10000000
-- @tick.overrun skip
-- Managed by the client instance. This session never submits player actions.
local config = require("lib.config")
local map_heat = require("lib.observation.map_heat")
local terrain = require("lib.terrain")

local MAPS = "/work/bot/maps"
local MIN_KILLS, WINDOW_MS = 3, 30000

-- One positive record must represent one monster killed with experience
-- credited to this character. Raw EXP changes (including quests/party gains)
-- and mobs leaving a scene are deliberately not inputs to this gate.
local function active_kill_window(rewards)
    local seen, count, highest = {}, 0, nil
    for _, kill in ipairs(rewards.kills) do
        if kill.experience > 0 and kill.age_ms >= 0 and kill.age_ms <= WINDOW_MS and not seen[kill.sequence] then
            seen[kill.sequence] = true
            count = count + 1
            highest = math.max(highest or 0, kill.sequence)
        end
    end
    if count >= MIN_KILLS then return true, nil, highest end
    return false, "awaiting_three_kills", highest
end

-- Only the managed observer can read contributor rewards. Publish to the active
-- worker only; a full board must not affect map heat or stop combat.
local function share_rewards(context, character, rewards, highest)
    local state, now = context.state, context.tick.time
    if not state.share_enabled or not context.shared or now < (state.next_share or 0) then return end
    state.next_share = now + 0.5
    local party = context.shared.read("agent.kpq")
    local binding = party and party.value
    if binding and binding.actor == character.id and binding.worker then
        -- 首关只用新鲜的本人贡献佐证本趟进展，不从累计经验反推某只怪的归属。
        for _, kill in ipairs(rewards.kills) do
            if kill.sequence == highest and kill.age_ms >= 0 and kill.age_ms < 900 then
                context.shared.publish("agent.kpq.reward", {
                    worker = binding.worker, actor = character.id, scene = rewards.scene_generation,
                    at = now - kill.age_ms / 1000, sequence = highest,
                }, 900, "scene")
                break
            end
        end
        return
    end
    local fact = context.shared.read("agent.goal.request")
    local request = fact and fact.value
    if type(request) ~= "table" or request.kind ~= "hunt" or request.character_id ~= character.id
        or request.map_id ~= rewards.map_id or request.scene_generation ~= rewards.scene_generation then return end
    context.shared.publish("agent.hunt.rewards", {
        controller = fact.session_id, request_id = request.request_id, character_id = character.id,
        map_id = rewards.map_id, scene_generation = rewards.scene_generation, observed_at = now,
        reward_exp = rewards.total_experience, reward_seq = highest,
    }, 900, "scene")
end

local function main(context)
    local state = context.state
    local root = config.root(context)
    local collect = config.enabled(root, "map_heat")
    state.share_enabled = config.enabled(root, "metrics")
    if not collect then
        -- 观察会话仍随客户端常驻；停用期间不写热力，也不跨越停用区间累加驻留时间。
        state.heat, state.visit, state.candidate, state.was_enabled = nil, nil, nil, nil
        if not state.share_enabled then
            state.reward_exp, state.reward_seq = nil, nil
            return "waiting", "disabled"
        end
    end
    local tick, game = context.tick, context.game
    local world, character = game.world, game.character
    local map_id, generation = world.map_id, world.scene_generation
    local ready = world.ready and map_id ~= nil and generation ~= nil
    local changed = state.map_id ~= map_id or state.generation ~= generation or not ready
    if changed then
        state.map_id, state.generation = map_id, generation
        state.graph, state.visit, state.candidate = nil, nil, nil
        state.reward_exp, state.reward_seq, state.next_share = nil, nil, nil
    end
    local enabled, wait_reason, rewards, highest
    if ready and character and character.hp and character.hp > 0 then
        rewards = game.combat_rewards
        if rewards and rewards.status == "ok" and rewards.source == "beidou_1_12_contributor_kill_reward"
            and rewards.map_id == map_id and rewards.scene_generation == generation then
            enabled, wait_reason, highest = active_kill_window(rewards)
            -- The native ring only shows the last three records for 30s. Every
            -- record increases the scene total; restart with an empty ring and
            -- a positive total has no count baseline until the next record.
            if rewards.total_experience == 0 then
                highest = 0
            elseif state.reward_exp == rewards.total_experience then
                highest = highest or state.reward_seq
            end
            state.reward_exp, state.reward_seq = rewards.total_experience, highest
            share_rewards(context, character, rewards, highest)
        else
            wait_reason = "kill_rewards_unavailable"
        end
    else
        wait_reason = "actor_unavailable"
    end

    if not collect then return "waiting", "disabled" end
    state.heat = state.heat or map_heat.new(MAPS)
    local previous_visit = state.visit
    local platform, key, target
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
                key = hint and hint.key or map_heat.context(context, nil, graph)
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
            if platform and hint and hint.object_id then
                local dynamic = game.scene
                for _, mob in ipairs(dynamic and dynamic.monsters or {}) do
                    if mob.object_id == hint.object_id and mob.active == true and mob.template_id and mob.x and mob.y then
                        local target_platform = terrain.platform_at(graph, mob.x, mob.y, tolerance)
                        if target_platform then target = map_heat.target(mob, target_platform) end
                        break
                    end
                end
            end
        end
    else
        state.visit, state.candidate = nil, nil
    end
    local visit = state.visit
    local ok, reason = map_heat.observe(state.heat, {time = tick.time, wall = os.time(), overrun = tick.overrun,
        map_id = map_id, scene = generation, platform = platform, active = enabled and platform ~= nil,
        ended = state.was_enabled and (changed or not enabled or previous_visit and previous_visit ~= visit),
        visit = visit and visit.platform == platform and visit or nil,
        key = key, level = character and character.level, exp = enabled and rewards.total_experience or nil,
        target = target})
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
