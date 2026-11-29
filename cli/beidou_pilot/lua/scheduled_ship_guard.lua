-- @tick.budget_ms 200
-- @tick.gear 3

local terrain = require("lib.terrain")
local move = require("lib.move")

local function fail(context, reason)
    context.game.player.stop()
    error(reason)
end

local function movement_world(context, graph)
    local character = context.game.character or {}
    local physics = character.physics or {}
    local on_ground = character.on_ground
    if on_ground == nil then on_ground = physics.on_ground end
    return {
        ready = context.scene.map_id ~= nil and context.scene.scene_generation ~= nil,
        map_id = context.scene.map_id,
        scene_generation = context.scene.scene_generation,
        character = {
            x = character.x,
            y = character.y,
            on_ground = on_ground,
            platform = type(character.x) == "number" and type(character.y) == "number"
                and terrain.platform_at(graph, character.x, character.y, graph.model.stand_height) or nil,
        },
    }
end

local function main(context)
    local options, scene, character = context.options, context.scene, context.game.character
    if not scene or scene.instance_id ~= options.instance_id or not character
        or character.id ~= options.character_id then
        return fail(context, "ship_identity_changed")
    end
    local map_id, generation = scene.map_id, scene.scene_generation
    if type(map_id) ~= "number" or type(generation) ~= "number" then
        return fail(context, "ship_scene_unavailable")
    end
    local state = context.state
    if map_id == options.target_map then
        context.game.player.stop()
        return "done"
    end
    if map_id == options.waiting_map or map_id == options.cabin_map then
        if state.stopped_generation ~= generation then
            context.game.player.stop()
            state.stopped_generation = generation
        end
        state.generation, state.graph, state.mover = generation, nil, nil
        state.portal_phase, state.portal_started, state.portal_stable_started, state.replans = nil, nil, nil, 0
        state.edge_fallback, state.edge_fallback_started = nil, nil
        return
    end
    if map_id ~= options.deck_map then
        return fail(context, "ship_unexpected_map")
    end
    local live_scene = context.game.scene
    local monsters = type(live_scene) == "table" and live_scene.monsters or nil
    if type(monsters) ~= "table" then
        return fail(context, "ship_monsters_unknown")
    end
    for _, monster in ipairs(monsters) do
        if type(monster) ~= "table" or type(monster.template_id) ~= "number" then
            return fail(context, "ship_monster_identity_unknown")
        end
        if monster.template_id == options.balrog_id then
            return fail(context, "ship_balrog_present")
        end
    end
    if state.generation ~= generation then
        context.game.player.stop()
        state.generation, state.graph, state.mover, state.replans = generation, nil, nil, 0
        state.portal_phase, state.portal_started, state.portal_stable_started = nil, nil, nil
        state.edge_fallback, state.edge_fallback_started = nil, nil
    end
    if state.portal_phase then
        local player = context.game.player
        if state.portal_phase == "align" then
            local terrain_scene = scene.terrain
            local portals = type(terrain_scene) == "table" and terrain_scene.portals or nil
            if type(portals) ~= "table" then return fail(context, "ship_cabin_portal_unknown") end
            local matches = 0
            for _, portal in ipairs(portals) do
                if type(portal) == "table" and portal.name == options.portal_name then
                    matches = matches + 1
                    if portal.malformed == true or portal.x ~= options.portal_x or portal.y ~= options.portal_y
                        or portal.type ~= 1 or portal.target_map_id ~= options.cabin_map
                        or portal.target_name ~= options.portal_target_name or portal.script ~= nil then
                        return fail(context, "ship_cabin_portal_mismatch")
                    end
                end
            end
            if matches ~= 1 then return fail(context, "ship_cabin_portal_mismatch") end
            local physics = character.physics
            local velocity = type(physics) == "table" and physics.velocity or nil
            local on_ground = character.on_ground
            if on_ground == nil and type(physics) == "table" then on_ground = physics.on_ground end
            if type(character.x) ~= "number" or type(character.y) ~= "number" or on_ground ~= true
                or type(velocity) ~= "table" or type(velocity.x) ~= "number" then
                return fail(context, "ship_cabin_portal_observation_unknown")
            end
            if context.tick.time - state.portal_started > 10 then
                return fail(context, "ship_cabin_portal_align_timeout")
            end
            if math.abs(character.y - options.portal_y) > 40 then
                return fail(context, "ship_cabin_portal_platform_mismatch")
            end
            if math.abs(character.x - options.portal_x) > 6 then
                state.portal_stable_started = nil
                if not player.move(character.x < options.portal_x and "right" or "left") then
                    return fail(context, "ship_cabin_portal_unsupported")
                end
                return
            end
            if math.abs(velocity.x) > 1 then
                state.portal_stable_started = nil
                if not player.move(nil) then return fail(context, "ship_cabin_portal_unsupported") end
                return
            end
            player.stop()
            if not state.portal_stable_started then
                state.portal_stable_started = context.tick.time
                return
            end
            if context.tick.time - state.portal_stable_started < 0.2 then return end
            if not player.move("up") then return fail(context, "ship_cabin_portal_unsupported") end
            state.portal_phase, state.portal_started, state.portal_stable_started = "release", context.tick.time, nil
            return
        end
        if state.portal_phase == "release" then
            if context.tick.time - state.portal_started < 0.1 then return end
            player.stop()
            state.portal_phase, state.portal_started = "waiting", context.tick.time
            return
        end
        player.stop()
        if context.tick.time - state.portal_started > 3 then
            return fail(context, "ship_cabin_portal_not_entered")
        end
        return
    end
    local terrain_scene = scene.terrain
    if not terrain_scene or terrain_scene.status ~= "available" then
        return fail(context, "ship_terrain_unavailable")
    end
    if not state.graph then
        local graph, reason = terrain.build(terrain_scene.navigation)
        if not graph then return fail(context, reason or "ship_terrain_unavailable") end
        state.graph = graph
    end
    local graph = state.graph
    local target = terrain.platform_at(graph, options.portal_x, options.portal_y, graph.model.stand_height)
    if not target then return fail(context, "ship_cabin_platform_unknown") end
    local world = movement_world(context, graph)
    local current = world.character
    if state.edge_fallback then
        local player = context.game.player
        if type(current.x) ~= "number" or type(current.y) ~= "number" then
            return fail(context, "ship_cabin_edge_fallback_position_unknown")
        end
        if context.tick.time - state.edge_fallback_started > 8 then
            return fail(context, "ship_cabin_edge_fallback_timeout")
        end
        if type(current.on_ground) ~= "boolean" then
            return fail(context, "ship_cabin_edge_fallback_ground_unknown")
        end
        if current.on_ground ~= true then
            if not player.move(nil) then return fail(context, "ship_cabin_edge_fallback_unsupported") end
            return
        end
        if current.y < 100 then
            if current.platform ~= 12 or current.x < -30 or current.x > 310 then
                return fail(context, "ship_cabin_edge_fallback_landing")
            end
            if not player.move(current.x <= 305 and "right" or nil) then
                return fail(context, "ship_cabin_edge_fallback_unsupported")
            end
            return
        end
        if current.platform ~= target then return fail(context, "ship_cabin_edge_fallback_landing") end
        state.edge_fallback, state.edge_fallback_started, state.mover = nil, nil, nil
        player.stop()
        return
    end
    if not state.mover then
        if type(current.x) ~= "number" or type(current.y) ~= "number" then return end
        if current.on_ground ~= true or not current.platform then return end
        local movement = character.movement
        if not movement or type(movement.max_speed) ~= "number" or type(movement.max_jump_height) ~= "number" then
            return fail(context, "ship_movement_unavailable")
        end
        local rejected = {}
        local edges, reason = terrain.plan(graph, current.platform, target, {
            speed = movement.max_speed,
            max_jump_height = movement.max_jump_height,
            drop_policy = "conservative",
            drop_rejections = rejected,
        })
        if not edges or (#edges == 0 and current.platform ~= target) then
            return fail(context, reason or "ship_cabin_no_path")
        end
        if current.platform == target then
            edges = {{
                kind = "walk",
                from = target,
                to = target,
                x = current.x,
                destination = options.portal_x,
                rise = 0,
            }}
        end
        state.mover = move.new(graph)
        local ok, set_error = move.set_path(state.mover, edges)
        if not ok then return fail(context, set_error or "ship_cabin_path_invalid") end
    end
    local active_edge = state.mover.edges and state.mover.edges[state.mover.index]
    if active_edge and active_edge.kind == "walk"
        and (type(current.x) ~= "number" or type(current.y) ~= "number"
            or current.on_ground ~= true or current.platform ~= active_edge.from) then
        return fail(context, "ship_cabin_walk_observation_unknown")
    end
    local status, reason = move.step(state.mover, context, world)
    if status == "failed" then
        if reason == "downjump_unavailable" and current.on_ground == true
            and current.platform == 12 and target == 1 and current.x >= -30 and current.x <= 0
            and current.y >= -70 and current.y <= -30 then
            local source, destination = graph.platforms[current.platform], graph.platforms[target]
            local source_segments = source and source.segments
            local destination_segments = destination and destination.segments
            if source and destination and source.left == -153 and source.right == 301
                and destination.left == -152 and destination.right == 665
                and type(source_segments) == "table" and #source_segments == 4
                and source_segments[1] == -153 and source_segments[2] == 301
                and source_segments[3] == 40 and source_segments[4] == -248
                and type(destination_segments) == "table" and #destination_segments == 20
                and destination_segments[1] == -152 and destination_segments[2] == -36
                and destination_segments[3] == 166 and destination_segments[4] == 166
                and destination_segments[5] == -36 and destination_segments[6] == 63
                and destination_segments[7] == 166 and destination_segments[8] == 166
                and destination_segments[9] == 63 and destination_segments[10] == 152
                and destination_segments[11] == 166 and destination_segments[12] == 166
                and destination_segments[13] == 152 and destination_segments[14] == 335
                and destination_segments[15] == 166 and destination_segments[16] == 156
                and destination_segments[17] == 335 and destination_segments[18] == 665
                and destination_segments[19] == 156 and destination_segments[20] == 113 then
                state.edge_fallback, state.edge_fallback_started = true, context.tick.time
                state.mover = nil
                context.game.player.stop()
                return
            end
        end
        if (reason == "landing_mismatch" or reason == "timeout")
            and current.on_ground == true and current.platform and (state.replans or 0) < 3 then
            state.replans = (state.replans or 0) + 1
            state.mover = nil
            context.game.player.stop()
            return
        end
        return fail(context, reason or "ship_cabin_move_failed")
    end
    if status == "done" then
        state.mover = nil
        state.portal_phase, state.portal_started, state.portal_stable_started = "align", context.tick.time, nil
        context.game.player.stop()
    end
end
