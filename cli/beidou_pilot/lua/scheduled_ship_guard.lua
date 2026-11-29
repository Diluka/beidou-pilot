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
        state.portal_phase, state.portal_started, state.replans = nil, nil, 0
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
    if state.portal_phase then
        local player = context.game.player
        if state.portal_phase == "settle" then
            player.stop()
            if context.tick.time - state.portal_started < 0.15 then return end
            if not player.move("up") then return fail(context, "ship_cabin_portal_unsupported") end
            state.portal_phase, state.portal_started = "release", context.tick.time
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
    if state.generation ~= generation then
        local graph, reason = terrain.build(terrain_scene.navigation)
        if not graph then return fail(context, reason or "ship_terrain_unavailable") end
        state.generation, state.graph, state.mover, state.replans = generation, graph, nil, 0
    end
    local graph = state.graph
    local world = movement_world(context, graph)
    local current = world.character
    if type(current.x) ~= "number" or type(current.y) ~= "number" or current.on_ground ~= true
        or not current.platform then
        return
    end
    if not state.mover then
        local target = terrain.platform_at(graph, options.portal_x, options.portal_y, graph.model.stand_height)
        local movement = character.movement
        if not target then return fail(context, "ship_cabin_platform_unknown") end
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
    local status, reason = move.step(state.mover, context, world)
    if status == "failed" then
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
        state.portal_phase, state.portal_started = "settle", context.tick.time
        context.game.player.stop()
    end
end
