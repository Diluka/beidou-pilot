local gate = require("lib.behavior_session")
local world_module = require("lib.world")
local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local target = require("lib.target")
local travel = require("lib.travel")
local events = require("lib.io")
local portal = require("lib.behavior_portal")
local M = {}

function M.main(context)
    local s = context.state
    s.navigate_gate = s.navigate_gate or {}
    local world = world_module.observe(context)
    local scene_generation = world and world.ready and world.scene_generation or nil
    if world and world.character and world.character.hp and world.character.hp <= 0 then scene_generation = nil end
    local active, status = gate.step(context, s.navigate_gate, "navigate", scene_generation, function(goal)
        local id = goal.request_id
        if not id then return end
        s.navigate_results = s.navigate_results or {}
        local result = s.navigate_results[id]
        if result then
            context.shared.publish("bot.navigate_result", result, 3000, "role")
            return
        end
        local function finish(status, reason)
            context.game.player.stop("owned")
            result = {request_id = id, generation = goal.generation, status = status, reason = reason}
            s.navigate_results[id] = result
            s.navigate_request = nil
            context.shared.publish("bot.navigate_result", result, 3000, "role")
        end
        local request = s.navigate_request
        if request and request.id ~= id then request = nil; s.navigate_request = nil end
        if not request then
            request = {id = id, kind = goal.move_kind, target = goal.target, route_path = goal.route_path,
                scene = scene_generation, map = world.map_id, controller = goal.controller_session_id,
                character_id = goal.character_id}
            s.navigate_request = request
            if request.kind == "map" or request.kind == "bound" then
                local destination = tonumber(request.target)
                if world.map_id == destination then finish("arrived"); return end
                local path = goal.route_path
                if request.kind == "map" then
                    if type(id) ~= "string" or not id:match("^[%w_-]+$")
                        or path ~= "/work/bot/routes/" .. id .. ".json" then
                        finish("failed", "route_unavailable"); return
                    end
                elseif type(path) ~= "string" or not path:match("^/work/bot/[%w_./-]+$")
                    or path:find("//", 1, true) or ("/" .. path .. "/"):find("/../", 1, true)
                    or ("/" .. path .. "/"):find("/./", 1, true) then
                    finish("failed", "route_unavailable"); return
                end
                local legs, route_goal = travel.load_route(path)
                if not legs or route_goal ~= destination or not legs[1] or legs[1].map ~= world.map_id then
                    finish("failed", "route_unavailable"); return
                end
                request.travel = travel.new(legs, route_goal)
            elseif request.kind == "npc" or request.kind == "point" then
                s.bot = s.bot or {}
                s.bot.target = request.kind .. ":" .. request.target
                request.nav = {generation = scene_generation, map_id = world.map_id,
                    instance_id = context.scene.instance_id, started = context.tick.time}
            else finish("failed", "invalid_move_kind"); return end
        end
        if request.interrupted then finish("failed", "navigation_interrupted"); return end
        if request.kind ~= goal.move_kind or request.target ~= goal.target
            or request.route_path ~= goal.route_path then finish("failed", "request_changed"); return end
        if request.kind ~= "bound" and goal.deadline and context.tick.time >= goal.deadline then finish("failed", "move_timeout"); return end
        if request.receipt then
            local receipt = request.receipt
            if not portal.matches(receipt, world, context.tick.time) or receipt.rope_armed_only and
                (not request.controller or request.controller ~= goal.controller_session_id
                    or request.character_id ~= goal.character_id) then
                finish("failed", "portal_result_unconfirmed"); return
            end
            request.receipt = nil
        elseif request.scene ~= scene_generation then
            finish("failed", "scene_changed"); return
        end
        request.scene = scene_generation
        if request.travel then
            local status, reason, event = travel.step(request.travel, context, world)
            portal.record(context, s, request.travel, goal.controller_session_id, id)
            if event then events.event(context, "travel/" .. event.kind, event) end
            if status == "done" then
                finish(world.map_id == tonumber(request.target) and "arrived" or "failed", world.map_id ~= tonumber(request.target) and "destination_unconfirmed" or nil)
            elseif status == "failed" then finish("failed", reason or "travel_failed") end
            return
        end
        local dialog = context.game.dialog
        if dialog and dialog.dialog_open == true then finish("failed", "dialog_open"); return end
        local scene = context.scene.terrain
        if not s.graph and scene and scene.status == "available" then
            s.graph = terrain.build(scene.navigation)
            if s.graph then shortcut.attach(s.graph, world.map_id, scene.portals) end
        end
        local character = world.character
        local status, reason = "wait", "terrain_unavailable"
        if s.graph then
            if character and character.x and character.y then
                character.platform = terrain.platform_at(s.graph, character.x, character.y, s.graph.model.stand_height)
            end
            local function ensure_mover()
                if not s.mover then s.mover = move.new(s.graph) end
                return s.mover
            end
            status, reason = target.step(context, world, request.nav, request.kind, request.target, ensure_mover)
        end
        if status == "wait" and (reason == "terrain_unavailable" or reason == "movement_unavailable"
            or reason == "character_unavailable" or reason == "scene_identity_unknown"
            or reason == "character_platform_unknown" and character.on_ground ~= true) then
            request.wait_since = request.wait_since or context.tick.time
            if context.tick.time - request.wait_since < 5 then
                context.game.player.move(nil)
                context.game.player.jump(false)
                return
            end
        else
            request.wait_since = nil
        end
        if status == "arrived" then finish("arrived")
        elseif status ~= "moving" then finish("failed", reason or "target_unavailable") end
    end, function()
        local request = s.navigate_request
        if request and request.travel then
            local route = request.travel
            request.receipt = portal.receipt(route)
            if request.receipt then
                route.graph, route.mover, route.path = nil, nil, nil
            else
                request.interrupted = true
            end
        elseif request then request.interrupted = true end
        s.graph, s.mover = nil, nil
    end)
    return active, portal.reason(context, status)
end
return M
