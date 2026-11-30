-- 按精确地图和 NPC 模板 ID 使用保守地形策略接近目标；调用方负责后续原生 GUI 交互。
local defaults = require("defaults")
local move = require("lib.move")
local shortcut = require("lib.shortcut")
local target = require("lib.target")
local terrain = require("lib.terrain")
local world_module = require("lib.world")

local M = {}
local INTERACTION_DISTANCE = {shop = 100, quest = 200}

local function load_target(path, label)
    local file = io.open(path, "r")
    if not file then return nil, label .. "_target_missing" end
    local values = {}
    for line in file:lines() do
        local key, value = line:match("^([%w_]+)=(.*)$")
        if not key or values[key] ~= nil then file:close(); return nil, label .. "_target_invalid" end
        values[key] = value
    end
    file:close()
    local map_id, npc_id = tonumber(values.map_id), tonumber(values.npc_id)
    local timeout_seconds = values.timeout_seconds == nil and 30 or tonumber(values.timeout_seconds)
    if not map_id or map_id <= 0 or map_id % 1 ~= 0
        or not npc_id or npc_id <= 0 or npc_id % 1 ~= 0
        or not timeout_seconds or timeout_seconds < 1 or timeout_seconds > 600
        or timeout_seconds % 1 ~= 0 then
        return nil, label .. "_target_invalid"
    end
    return {map_id = map_id, npc_id = npc_id, timeout_seconds = timeout_seconds}
end

function M.run(context, config_path, label)
    local player = context.game.player
    local function fail(reason)
        player.stop()
        return "failed", reason
    end
    local maximum_distance = INTERACTION_DISTANCE[label]
    if not maximum_distance then return fail("invalid_interaction_label") end
    local configured, config_error = load_target(config_path, label)
    if not configured then return fail(config_error) end
    local world = world_module.observe(context)
    if not world.ready or world.map_id ~= configured.map_id then return fail("wrong_" .. label .. "_map") end
    local scene = context.scene
    local terrain_scene = scene and scene.terrain
    if not scene or not scene.instance_id or not terrain_scene or terrain_scene.status ~= "available" then
        return fail("terrain_unavailable")
    end
    local character = world.character
    if not character or type(character.x) ~= "number" or type(character.y) ~= "number" then
        return fail("character_position_unknown")
    end
    local state = context.state
    local target_identity = "npc:" .. tostring(configured.npc_id)
    if state.bot and state.bot.target ~= target_identity then return fail(label .. "_target_changed") end
    state.bot = state.bot or {target = target_identity}
    if state.npc_generation and state.npc_generation ~= world.scene_generation then return fail("scene_changed") end
    state.npc_generation = world.scene_generation
    state.npc_started = state.npc_started or context.tick.time
    if context.tick.time - state.npc_started > configured.timeout_seconds then
        return fail(state.npc_wait_reason or "walk_timeout")
    end
    if not state.graph then
        local graph, reason = terrain.build(terrain_scene.navigation)
        if not graph then return fail(reason or "terrain_unavailable") end
        shortcut.attach(graph, world.map_id, terrain_scene.portals)
        state.graph = graph
        return
    end
    character.platform = terrain.platform_at(state.graph, character.x, character.y, state.graph.model.stand_height)
    if not character.platform then
        if character.on_ground == false and state.npc_navigation and state.npc_navigation.recovering then return end
        if not (character.on_ground == false and state.npc_navigation and state.npc_navigation.moving) then
            return fail("character_platform_unknown")
        end
    elseif state.npc_navigation then
        state.npc_navigation.recovering = nil
    end
    state.npc_navigation = state.npc_navigation or {
        generation = world.scene_generation,
        map_id = world.map_id,
        instance_id = scene.instance_id,
        started = context.tick.time,
        drop_policy = "conservative",
    }
    local navigation = state.npc_navigation
    local npcs = context.game.scene.npcs
    if type(npcs) ~= "table" then
        state.npc_wait_reason = "npcs_unavailable"
        return
    end
    local npc
    for _, observed in ipairs(npcs) do
        if observed.template_id == configured.npc_id then
            if npc then return fail("npc_identity_not_unique") end
            npc = observed
        end
    end
    if not npc then
        if navigation.object_id then return fail("target_disappeared") end
        state.npc_wait_reason = "no_target"
        return
    end
    if type(npc.object_id) ~= "number" or npc.object_id <= 0
        or type(npc.x) ~= "number" or type(npc.y) ~= "number" then
        return fail("npc_identity_unknown")
    end
    if state.npc_navigation.object_id and state.npc_navigation.object_id ~= npc.object_id then
        return fail("npc_identity_changed")
    end
    state.npc_navigation.object_id = npc.object_id
    local function interaction_reached()
        local dx, dy = character.x - npc.x, character.y - npc.y
        -- 商店对齐宿主 100px 二次门禁；任务对齐原生 talk 的 200px 门禁。
        -- 两条原生路径仍会重验精确 object/template 和 InputIdle。
        return character.on_ground == true and dx * dx + dy * dy <= maximum_distance * maximum_distance
    end
    if interaction_reached() then player.stop(); return "done" end

    if not navigation.moving and not navigation.point then
        if not navigation.approach_candidates then
            local candidates = {}
            local candidate_radius = maximum_distance - 1
            for platform_index, platform in ipairs(state.graph.platforms) do
                local best
                for segment_index = 1, #platform.segments, 4 do
                    local left, right = platform.segments[segment_index], platform.segments[segment_index + 1]
                    local y1, y2 = platform.segments[segment_index + 2], platform.segments[segment_index + 3]
                    local x = math.max(left, math.min(right, npc.x))
                    local y = left == right and y1 or y1 + (x - left) / (right - left) * (y2 - y1)
                    local dx, dy = x - npc.x, y - npc.y
                    local distance_sq = dx * dx + dy * dy
                    if distance_sq <= candidate_radius * candidate_radius
                        and (not best or distance_sq < best.distance_sq) then
                        best = {platform = platform_index, x = x, y = y, distance_sq = distance_sq}
                    end
                end
                if best then candidates[#candidates + 1] = best end
            end
            table.sort(candidates, function(left, right)
                return left.distance_sq < right.distance_sq
                    or left.distance_sq == right.distance_sq and left.platform < right.platform
            end)
            navigation.approach_candidates = candidates
            navigation.approach_index = 1
        end
        local candidate = navigation.approach_candidates[navigation.approach_index]
        if not candidate then
            return fail(navigation.approach_drop_rejected and "no_path:drop_rejected_unproven" or "no_path")
        end
        navigation.approach_index = navigation.approach_index + 1
        local planned = candidate.platform ~= character.platform
        local selected = not planned
        if planned then
            local movement = context.game.character.movement
            if not movement or not movement.max_speed or not movement.max_jump_height then
                return fail("movement_unavailable")
            end
            local rejected = {}
            local edges = terrain.plan(state.graph, character.platform, candidate.platform, {
                speed = movement.max_speed,
                max_jump_height = movement.max_jump_height,
                blocked = state.blocked or {},
                drop_policy = "conservative",
                drop_rejections = rejected,
            })
            if rejected.count then navigation.approach_drop_rejected = true end
            selected = edges and #edges > 0
        end
        if selected then
            navigation.point = {x = candidate.x, y = candidate.y}
            navigation.stop_distance = math.max(1, math.min(
                defaults.stop_distance,
                maximum_distance - math.sqrt(candidate.distance_sq) - 1
            ))
            if planned then return end
        else
            state.npc_wait_reason = navigation.approach_drop_rejected
                and "no_path:drop_rejected_unproven" or "no_path"
            return
        end
    end
    local status, reason = target.step(
        context,
        world,
        navigation,
        navigation.point and "point" or "npc",
        navigation.point and "" or tostring(configured.npc_id),
        function()
            if not state.mover then state.mover = move.new(state.graph) end
            return state.mover
        end
    )
    if interaction_reached() then
        player.stop()
        return "done"
    end
    if status == "arrived" then
        state.npc_wait_reason = "outside_" .. label .. "_interaction_range"
        return
    end
    if status == "failed" then
        state.npc_wait_reason = reason or "movement_failed"
        if navigation.approach_candidates and navigation.approach_index <= #navigation.approach_candidates then
            state.mover = nil
            navigation.point, navigation.stop_distance = nil, nil
            navigation.moving, navigation.to, navigation.final_walk = false, nil, nil
            return
        end
        return fail(state.npc_wait_reason)
    end
    if status == "wait" then state.npc_wait_reason = reason end
end

return M
