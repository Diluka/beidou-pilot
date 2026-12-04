local follow = require("legacy.lib.follow")
local terrain = require("lib.terrain")
local move = require("lib.move")
local io_module = require("lib.io")
local defaults = require("defaults")
local M = {}

function M.step(context, world, ensure_mover, tolerance)
    local memory = context.state
    local bot, character = memory.bot, world.character or {}
    local now, generation = context.tick.time, world.scene_generation
    local scene = context.scene and context.scene.terrain
    local terrain_ready = world.ready and scene and scene.status == "available"
        and memory.graph and memory.graph_generation == generation
    if terrain_ready then
        local skip_movement = false
        if bot.behavior_kind == "follow" then
            if memory.follow_blocked_generation ~= generation then
                memory.follow_blocked_generation, memory.follow_blocked = generation, {}
                memory.follow_unreachable, memory.follow_unreachable_event_at = nil, nil
                memory.follow_air_since, memory.follow_air_reason = nil, nil
            end
            -- A character already on a rope is not a valid grounded planner start.
            -- Do not disturb an edge that this mover itself is executing.
            local action, follow_error = follow.update(context, world)
            local current_edge = memory.mover and memory.mover.edges
                and memory.mover.edges[memory.mover.index or 1]
            local rope_active = memory.mover and memory.mover.status == "running" and memory.path_target
                and memory.path_target.scene_generation == generation and current_edge
                and (current_edge.kind == "rope" or current_edge.kind == "rope_grab"
                    or current_edge.kind == "rope_climb" or current_edge.kind == "rope_leave"
                    or current_edge.kind == "rope_hop")
                and (character.on_ground == false or memory.mover.on_rope == true)
            -- Do not replace or stop a rope edge while attached or airborne.
            -- Re-evaluate the moving target after the edge safely completes.
            if rope_active then action, follow_error = nil, nil end
            if memory.follow_rope_exit and (not action or action.kind ~= "move") then
                context.game.player.move(nil); context.game.player.jump(false)
                memory.follow_rope_exit = nil
            end
            local active = memory.mover and memory.mover.status == "running" and memory.path_target
            local physics = context.game.character and context.game.character.physics
            local vertical = physics and physics.velocity and physics.velocity.y
            local unknown_falling = character.on_ground == nil and type(vertical) == "number"
                and math.abs(vertical) > 10
            local unknown_rope = character.on_ground == nil and physics and vertical == nil
            if action and action.kind == "move"
                and (character.on_ground == false or unknown_falling or unknown_rope) and not active then
                local p = context.game.player
                local exit = memory.follow_rope_exit
                if not exit then
                    if memory.mover then move.stop(memory.mover) else p.move(nil) end
                    local physics = context.game.character and context.game.character.physics
                    local velocity = physics and physics.velocity
                    local rope
                    if character.on_ground ~= true and physics and (not velocity or velocity.y == nil) then
                        for _, candidate in ipairs(memory.graph.ropes or {}) do
                            if math.abs(character.x - candidate.x) <= 10
                                and character.y >= math.min(candidate.y1, candidate.y2)
                                and character.y <= math.max(candidate.y1, candidate.y2) then rope = candidate; break end
                        end
                    end
                    exit = {phase=rope and "observe" or "wait", started=now, x=character.x, y=character.y, rope=rope}
                    memory.follow_rope_exit = exit
                end
                if exit.phase == "observe" then
                    if math.abs(character.x - exit.x) > 1 or math.abs(character.y - exit.y) > 1 then
                        exit.phase = "wait"
                    elseif now - exit.started >= 0.15 then
                        exit.phase, exit.progress_time, exit.y = "down", now, character.y
                    end
                end
                if exit.phase == "down" then
                    local physics = context.game.character and context.game.character.physics
                    if physics and physics.velocity and type(physics.velocity.y) == "number" then
                        p.move(nil)
                        exit.phase = "fall"
                    end
                end
                if exit.phase == "fall" and now - exit.started >= 6 then exit.phase = "failed" end
                if exit.phase == "down" then
                    if character.y - exit.y >= 3 then exit.progress_time, exit.y = now, character.y end
                    if now - exit.started >= 6 then
                        exit.phase = "failed"
                    elseif now - exit.progress_time >= 1 then
                        -- Jump only towards a nearby, geometrically supported landing strip.
                        local best, distance
                        for _, platform in ipairs(memory.graph.platforms or {}) do
                            local margin = math.min(8, (platform.right - platform.left) / 4)
                            local x = math.max(platform.left + margin, math.min(platform.right - margin, character.x))
                            local dx = math.abs(x - character.x)
                            local y = terrain.platform_at(memory.graph, x, character.y + 20, 20)
                            if dx > 8 and dx <= 30 and y and memory.graph.platforms[y] == platform then
                                local clear = true
                                for i = 1, #(memory.graph.walls or {}), 3 do
                                    local wx, top, bottom = memory.graph.walls[i], memory.graph.walls[i+1], memory.graph.walls[i+2]
                                    if wx > math.min(x, character.x) and wx < math.max(x, character.x)
                                        and top <= character.y + 40 and bottom >= character.y - 20 then clear = false end
                                end
                                for _, obstacle in ipairs(memory.graph.platforms or {}) do
                                    if obstacle ~= platform then
                                        for i = 1, #obstacle.segments, 4 do
                                            local left, right = obstacle.segments[i], obstacle.segments[i+1]
                                            local y1, y2 = obstacle.segments[i+2], obstacle.segments[i+3]
                                            if right >= math.min(x, character.x) and left <= math.max(x, character.x)
                                                and math.min(y1, y2) <= character.y + 40
                                                and math.max(y1, y2) >= character.y - 20 then clear = false end
                                        end
                                    end
                                end
                                if clear and (not distance or dx < distance) then best, distance = x, dx end
                            end
                        end
                        if best then
                            exit.direction = best < character.x and "left" or "right"
                            exit.phase = "prepare_jump"
                        else
                            exit.phase = "failed"
                        end
                    else
                        if not p.move("down") then exit.phase = "failed" end
                    end
                end
                if exit.phase == "prepare_jump" then
                    p.move(nil, "y")
                    if p.move(exit.direction) then exit.phase, exit.jump_time = "jump", now else exit.phase = "failed" end
                elseif exit.phase == "jump" then
                    if p.move(exit.direction) and p.jump() then exit.phase, exit.jump_time = "flight", now
                    else exit.phase = "failed" end
                elseif exit.phase == "flight" then
                    if now - exit.jump_time >= 0.3 then p.jump(false) end
                    if now - exit.started >= 6 then exit.phase = "failed" end
                end
                if exit.phase == "failed" then p.move(nil); p.jump(false) end
                local reason = (exit.phase == "failed" or (exit.phase == "wait" and now - exit.started >= 2))
                    and "follow_ground_timeout" or "character_not_grounded"
                if memory.follow_air_reason ~= reason then
                    io_module.event(context, "follow/wait", {reason = reason, scene_generation = generation})
                    memory.follow_air_reason = reason
                end
                bot.last_error = reason
                return
            end
            if character.on_ground == true then
                if memory.follow_rope_exit then
                    context.game.player.move(nil); context.game.player.jump(false)
                    memory.follow_rope_exit = nil
                end
                memory.follow_air_since, memory.follow_air_reason = nil, nil
            end
            if action and action.kind == "move" then
                local from = world.character and world.character.platform
                local to = terrain.platform_at(memory.graph, action.x, action.y, tolerance)
                if from and to then
                    local path_target = memory.path_target
                    local target_moved = true
                    if memory.mover and memory.mover.status == "running" and path_target and path_target.platform == to
                        and path_target.scene_generation == generation
                        and path_target.x ~= nil and path_target.y ~= nil then
                        local dx, dy = action.x - path_target.x, action.y - path_target.y
                        local stop_distance = action.stop_distance or (bot.config or defaults).stop_distance
                            or defaults.stop_distance
                        target_moved = dx * dx + dy * dy >= stop_distance * stop_distance
                    end
                    if target_moved then
                        local character_data = context.game.character
                        local movement = character_data and character_data.movement or {}
                        local model = type(movement.model) == "table" and movement.model
                            or movement.defaults or movement.model_defaults or {}
                        local speed = movement.max_speed or model.max_speed
                        local max_jump_height = movement.max_jump_height or model.max_jump_height
                        if speed == nil or max_jump_height == nil then
                            bot.last_error = "movement_unavailable"
                            if memory.mover then move.stop(memory.mover) end
                            memory.path_target = nil
                            skip_movement = true
                        elseif not ensure_mover() then
                            memory.path_target = nil
                            skip_movement = true
                        else
                            local blocked = {}
                            for key, value in pairs(memory.blocked or {}) do blocked[key] = value end
                            for key, value in pairs(memory.follow_blocked) do blocked[key] = value end
                            local edges, plan_error = terrain.plan(memory.graph, from, to, {
                                speed = speed, max_jump_height = max_jump_height, blocked = blocked,
                            })
                            if edges and #edges == 0 and from == to and type(action.x) == "number" then
                                local character = world.character or {}
                                if type(character.x) == "number" then
                                    edges = {{
                                        kind = "walk", from = from, to = to,
                                        x = character.x, destination = action.x, rise = 0,
                                    }}
                                end
                            end
                            if from ~= to and (plan_error == "no_path" or (edges and #edges == 0)) then
                                memory.follow_unreachable = {from = from, to = to}
                                bot.last_error = "no_path"
                                io_module.event(context, "follow/wait", {reason = "no_path", from = from, to = to,
                                    scene_generation = generation, attempted_edges = memory.follow_blocked})
                                action = follow.update(context, world)
                            elseif edges then
                                local set, set_error = move.set_path(memory.mover, edges)
                                if set then
                                    memory.path_target = {
                                        platform = to, scene_generation = generation, x = action.x, y = action.y,
                                    }
                                else
                                    bot.last_error = set_error or "set_path_failed"
                                    move.stop(memory.mover)
                                    memory.path_target = nil
                                end
                            else
                                bot.last_error = plan_error or "path_plan_failed"
                                move.stop(memory.mover)
                                memory.path_target = nil
                            end
                        end
                    end
                else
                    if memory.mover then move.stop(memory.mover) end
                    context.game.player.move(nil)
                    context.game.player.jump(false)
                    context.game.player.skill(nil)
                    memory.path_target = nil
                    skip_movement = true
                end
            elseif follow_error and follow_error ~= "not_implemented" then
                bot.last_error = follow_error
            end
            if action and action.kind == "wait" then
                if memory.mover then move.stop(memory.mover) end
                memory.path_target = nil
                skip_movement = true
            end
        end

        local movement_status
        if not skip_movement and memory.mover and bot.behavior_kind == "follow" then
            local movement_error
            movement_status, movement_error = move.step(memory.mover, context, world)
            if movement_status == "failed" and movement_error and movement_error ~= "not_implemented" then
                local edge = memory.mover.edges and memory.mover.edges[memory.mover.index or 1]
                if edge and type(edge.from) == "number" and type(edge.to) == "number" and type(edge.kind) == "string" then
                    local key = string.format("%d:%d:%s", edge.from, edge.to, edge.kind)
                    memory.follow_blocked[key] = true
                elseif memory.path_target and character.platform then
                    memory.follow_unreachable = {from = character.platform, to = memory.path_target.platform}
                    io_module.event(context, "follow/wait", {reason = "no_path", from = character.platform,
                        to = memory.path_target.platform, scene_generation = generation,
                        attempted_edges = memory.follow_blocked})
                end
                bot.last_error = movement_error
                local physics = context.game.character and context.game.character.physics
                local velocity = physics and physics.velocity
                io_module.event(context, "error", {reason = movement_error, edge = edge})
                if memory.follow_diagnostic_generation ~= generation or not memory.follow_diagnostic_at
                    or now - memory.follow_diagnostic_at >= 10 then
                    io_module.event(context, "follow/move_failure", {reason = movement_error,
                        edge_from = edge and edge.from, edge_to = edge and edge.to,
                        edge_kind = edge and edge.kind, edge_x = edge and edge.x,
                        edge_destination = edge and edge.destination, rope_index = edge and edge.rope_index,
                        shortcut_id = edge and edge.shortcut_id,
                        phase = memory.mover.phase, edge_index = memory.mover.index,
                        x = character.x, y = character.y, platform = character.platform, on_ground = character.on_ground,
                        velocity_x = velocity and velocity.x, velocity_y = velocity and velocity.y,
                        scene_generation = generation})
                    memory.follow_diagnostic_generation, memory.follow_diagnostic_at = generation, now
                end
                move.stop(memory.mover)
                memory.path_target = nil
            end
        end

    end
end

return M
