local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local io_module = require("lib.io")
local M = {}
local ENTRANCE_TYPES = {[1]=true, [2]=true, [3]=true, [6]=true, [10]=true}

function M.load_route(path, strict)
    local file = io.open(path, "r")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    if strict then
        -- The route generator writes this envelope and these four waypoint fields.
        -- Reject malformed text before even considering a live portal.
        local start, goal, entries = text:match('^%s*{%s*"from"%s*:%s*(%d+)%s*,%s*"goal"%s*:%s*(%d+)%s*,%s*"legs"%s*:%s*(%b[])%s*}%s*$')
        if not entries then return nil end
        local legs, rest = {}, entries:sub(2, -2)
        while true do
            local map, portal, x, y, next_pos = rest:match(
                '^%s*{%s*"map"%s*:%s*(%d+)%s*,%s*"portal"%s*:%s*"([^"\\%c]+)"%s*,%s*"x"%s*:%s*(-?%d+%.?%d*)%s*,%s*"y"%s*:%s*(-?%d+%.?%d*)%s*}%s*()')
            if not map or x:sub(-1) == "." or y:sub(-1) == "." then return nil end
            legs[#legs + 1] = {map = tonumber(map), portal = portal, x = tonumber(x), y = tonumber(y)}
            if next_pos > #rest then break end
            if rest:sub(next_pos, next_pos) ~= "," then return nil end
            rest = rest:sub(next_pos + 1)
        end
        if tonumber(start) ~= legs[1].map then return nil end
        return legs, tonumber(goal)
    end
    local goal = tonumber(text:match('"goal"%s*:%s*(%d+)'))
    local legs = {}
    for map, portal, x, y in text:gmatch('"map"%s*:%s*(%d+),%s*"portal"%s*:%s*"([^"]*)",%s*"x"%s*:%s*(-?%d+%.?%d*),%s*"y"%s*:%s*(-?%d+%.?%d*)') do
        legs[#legs + 1] = {map = tonumber(map), portal = portal, x = tonumber(x), y = tonumber(y)}
    end
    local count = 0
    for _ in text:gmatch('"map"%s*:') do count = count + 1 end
    local start = tonumber(text:match('"from"%s*:%s*(%d+)'))
    if #legs == 0 or #legs ~= count or not goal or start ~= legs[1].map then return nil end
    return legs, goal
end

function M.new(legs, goal)
    return {legs = legs, goal = goal, index = 1}
end

function M.retreat_start(legs, goal, current_map, safe_map)
    local function map_id(value)
        return type(value) == "number" and value >= 1 and value % 1 == 0
    end
    local function coordinate(value)
        return type(value) == "number" and value == value and value > -math.huge and value < math.huge
    end
    if type(legs) ~= "table" or #legs == 0 or not map_id(goal) or not map_id(current_map)
        or not map_id(safe_map) then
        return nil, "route_invalid"
    end
    if goal ~= safe_map then return nil, "goal_mismatch" end
    local seen, current_count, index = {}, 0, nil
    for i = 1, #legs do
        local leg = legs[i]
        if type(leg) ~= "table" or not map_id(leg.map) or type(leg.portal) ~= "string"
            or not coordinate(leg.x) or not coordinate(leg.y) then
            return nil, "route_invalid"
        end
        seen[leg.map] = (seen[leg.map] or 0) + 1
        if leg.map == current_map then current_count, index = current_count + 1, i end
    end
    for i = 1, #legs do
        local target = legs[i + 1] and legs[i + 1].map or goal
        if legs[i].map == target then return nil, "route_self_loop" end
    end
    if current_count == 0 then return nil, "current_map_unavailable" end
    if current_count ~= 1 or seen[goal] then return nil, "route_ambiguous" end
    for _, count in pairs(seen) do
        if count ~= 1 then return nil, "route_ambiguous" end
    end
    return {legs = legs, goal = goal, index = index, retreat = true}
end

-- The ordinary activation window also used by lib.target for portal approach.
local function in_portal_range(x, y, portal)
    local dy = y - portal.y
    return math.abs(x - portal.x) < 25 and dy > -100 and dy < 25
end

-- Only use ordinary up portals from the observed scene, and only if their
-- declared target reconnects to the already planned forward itinerary.
local function alternate_exits(s, portals)
    local alternatives = {}
    if not portals then return alternatives end
    local remaining = {[s.goal] = #s.legs + 1}
    for index = #s.legs, s.index + 1, -1 do remaining[s.legs[index].map] = index end
    local names, points = {}, {}
    for _, portal in ipairs(portals) do
        if portal.name then names[portal.name] = (names[portal.name] or 0) + 1 end
        if portal.x and portal.y then
            local key = string.format("%d:%d", portal.x, portal.y)
            points[key] = (points[key] or 0) + 1
        end
    end
    local original = s.legs[s.index]
    for _, portal in ipairs(portals) do
        local next_index = remaining[portal.target_map_id]
        if next_index and portal.target_map_id ~= original.map and not portal.malformed
            and portal.type == 2 and (portal.script == nil or portal.script == "")
            and portal.name and portal.name ~= "" and names[portal.name] == 1
            and portal.target_name and portal.target_name ~= ""
            and portal.x and portal.y and points[string.format("%d:%d", portal.x, portal.y)] == 1
            and (portal.x ~= original.x or portal.y ~= original.y) then
            alternatives[#alternatives + 1] = {map = original.map, portal = portal.name, x = portal.x, y = portal.y,
                next_index = next_index, to = portal.target_map_id}
        end
    end
    table.sort(alternatives, function(a, b)
        if a.next_index ~= b.next_index then return a.next_index < b.next_index end
        return a.portal < b.portal
    end)
    return alternatives
end

local function stop(s, context, preserve_action, preserve_portal_confirmation)
    if preserve_action then
        context.game.player.move(nil)
        if s.mover and s.mover.jump_held then context.game.player.jump(false) end
    else
        context.game.player.stop("owned")
    end
    local preserve_terminal_landing = preserve_portal_confirmation and s.edge_recovery and s.edge_recovery.terminal
    if not preserve_terminal_landing then s.graph, s.mover = nil, nil end
    s.path, s.platform_wait, s.blocked, s.portal_settling, s.reciprocal_settling = nil, nil, nil, nil, nil
    if not preserve_portal_confirmation then
        s.portal_origin,s.reciprocal_entry=nil,nil
        s.portal_wait, s.rope_portal, s.rope_portal_armed, s.suspended_at, s.generation = nil, nil, nil, nil, nil
        s.alternate, s.alternatives, s.alternate_index = nil, nil, nil
    end
    -- The one-shot marker survives suspension so the same request cannot
    -- submit another Down after its active handoff is discarded.
    s.rope_start = nil
    -- Suspending a terminal landing check must not reopen the exhausted action.
    if not preserve_terminal_landing then s.edge_retries, s.edge_retry_wait, s.edge_recovery = nil, nil, nil end
end

function M.stop(s, context)
    stop(s, context, false, false)
end

function M.stop_preserving_action(s, context)
    stop(s, context, true, false)
end

function M.suspend(s, context, preserve_action)
    stop(s, context, preserve_action, true)
    s.suspended_at = s.suspended_at or context.tick.time
end

-- Route state is owned by the caller and persists across ticks.
function M.step(s, context, world)
    local p = context.game.player
    local function fail(reason)
        p.stop("owned")
        local edge = reason ~= "dialog_open" and s.mover and s.mover.last_failure or nil
        context.game.log("travel failed: " .. reason .. (edge and string.format(
            " edge=%s %s:%s x=%s dest=%s rise=%s landing=(%s,%s) platform=%s phase=%s start=%s attempts=%s grab_y=%s runup_target=%s runup_speed=%s min_speed=%s detail=%s rope=%s top=%s bottom=%s target_y=%s target_bounds=(%s,%s) leave_x=%s top_exit=%s actual_platform=%s vx=%s vy=%s",
            tostring(edge.kind), tostring(edge.from), tostring(edge.to), tostring(edge.x),
            tostring(edge.destination), tostring(edge.rise), tostring(edge.landing_x),
            tostring(edge.landing_y), tostring(edge.landing_platform), tostring(edge.phase),
            tostring(edge.grab_start_phase), tostring(edge.attempts), tostring(edge.grab_y),
            tostring(edge.runup_target), tostring(edge.runup_speed), tostring(edge.runup_min_speed), tostring(edge.detail),
            tostring(edge.rope_index), tostring(edge.rope_top), tostring(edge.rope_bottom), tostring(edge.target_y),
            tostring(edge.target_left), tostring(edge.target_right), tostring(edge.leave_target_x), tostring(edge.leave_top_exit),
            tostring(edge.actual_platform), tostring(edge.velocity_x), tostring(edge.velocity_y)) or ""))
        return "failed", reason, {kind = "failed", reason = reason, index = s.index, edge = edge}
    end
    s.index = s.index or 1
    local original = s.legs[s.index]
    if not original then p.stop("owned"); context.game.log("route complete"); return "done", nil, {kind = "done", index = s.index} end
    local leg = s.alternate or original
    if not world.ready or not world.character or world.map_id == nil then
        return fail("world_unavailable")
    end
    local now = context.tick.time
    local function edge_failure_data(reason, edge, blocked, attempt)
        local data = {index = s.index, map = world.map_id, reason = reason, edge = edge,
            blocked = blocked, attempt = attempt}
        if edge then
            data.edge_kind, data.edge_from, data.edge_to = edge.kind, edge.from, edge.to
            data.edge_x, data.edge_destination, data.edge_rise = edge.x, edge.destination, edge.rise
            data.edge_provenance = edge.provenance
            data.phase, data.attempts = edge.phase, edge.attempts
            data.source_left, data.source_right = edge.source_left, edge.source_right
            data.target_left, data.target_right = edge.target_left, edge.target_right
            data.launch_x, data.launch_y, data.launch_speed = edge.launch_x, edge.launch_y, edge.launch_speed
            data.launch_source, data.launch_min_speed = edge.launch_source, edge.launch_min_speed
            data.launch_direction, data.launch_contract_source = edge.launch_direction, edge.launch_contract_source
            data.launch_model_speed, data.launch_model_jump_height = edge.launch_model_speed, edge.launch_model_jump_height
            data.runup_target, data.runup_launch_x = edge.runup_target, edge.runup_launch_x
            data.runup_distance, data.runup_available_distance = edge.runup_distance, edge.runup_available_distance
            data.launch_velocity_x, data.launch_velocity_y = edge.launch_velocity_x, edge.launch_velocity_y
            data.landing_x, data.landing_y, data.landing_platform = edge.landing_x, edge.landing_y,
                edge.landing_platform
            data.landing_distance, data.landing_ambiguous = edge.landing_distance, edge.landing_ambiguous
            data.landing_candidates = edge.landing_candidates
            data.expected_platform, data.actual_platform = edge.to, edge.actual_platform or edge.landing_platform
            data.expected_y = edge.target_y
            data.on_ground, data.velocity_x, data.velocity_y = edge.on_ground, edge.velocity_x, edge.velocity_y
            if edge.kind == "horizontal_jump" or edge.kind == "jumpup" then
                data.jump_submitted = edge.launch_source == "jump_command"
                data.interruption_evidence = edge.jump_hp_loss
            end
        end
        return data
    end
    if s.suspended_at then
        local paused = math.max(0, now - s.suspended_at)
        if s.started then s.started = s.started + paused end
        if s.portal_wait then s.portal_wait = s.portal_wait + paused end
        if s.reciprocal_entry then s.reciprocal_settling=now end
        if s.edge_recovery and s.edge_recovery.terminal then
            s.edge_recovery.started = s.edge_recovery.started + paused
            -- Observations across a suspension are not a continuous grounded sample.
            s.edge_recovery.platform, s.edge_recovery.stable_since = nil, nil
        end
        s.suspended_at = nil
    end
    s.started = s.started or now
    local next_index = leg.next_index or s.index + 1
    local expected = s.legs[next_index] and s.legs[next_index].map or s.goal
    if s.reciprocal_entry and (s.reciprocal_entry.map~=world.map_id
        or s.reciprocal_entry.generation~=world.scene_generation
        or expected~=s.reciprocal_entry.source_map) then
        s.reciprocal_entry,s.reciprocal_settling=nil,nil
    end
    if world.map_id ~= leg.map then
        local transitioned = not s.retreat or world.scene_generation ~= s.generation
        if transitioned and (s.portal_wait or s.rope_portal_armed) and world.map_id == expected then
            p.stop("owned")
            context.game.log(string.format("portal %s confirmed, leg %d/%d", tostring(leg.portal), s.index, #s.legs))
            local event = {kind = "portal/confirmed", index = s.index, map = world.map_id, portal = leg.portal}
            if s.portal_origin and s.portal_origin.target_map == world.map_id
                and type(s.portal_origin.generation)=="number" and type(world.scene_generation)=="number"
                and s.portal_origin.generation ~= world.scene_generation then
                s.reciprocal_entry = {source_map=s.portal_origin.map,source_name=s.portal_origin.name,
                    target_name=s.portal_origin.target_name,map=world.map_id,generation=world.scene_generation}
            else
                s.reciprocal_entry=nil
            end
            s.portal_origin,s.reciprocal_settling=nil,nil
            s.index, s.retries, s.started = next_index, 0, now
            s.graph, s.mover, s.path, s.portal_wait, s.generation, s.blocked = nil, nil, nil, nil, nil, nil
            s.platform_wait, s.rope_portal, s.rope_portal_armed = nil, nil, nil
            s.edge_retries, s.edge_retry_wait, s.edge_recovery = nil, nil, nil
            s.alternate, s.alternatives, s.alternate_index = nil, nil, nil
            return "running", nil, event
        end
        return fail("unexpected_map")
    end
    local dialog_open = context.game.dialog and context.game.dialog.dialog_open == true
    if dialog_open and not s.portal_wait and not s.rope_portal_armed then
        return fail("dialog_open")
    end
    if s.retreat then
        local observed = context.scene and context.scene.terrain
        if not observed or observed.status ~= "available" or type(observed.portals) ~= "table" then
            return fail("retreat_portal_unavailable")
        end
        local portal, matches = nil, 0
        for _, candidate in ipairs(observed.portals) do
            if type(candidate) == "table" and candidate.name == leg.portal then
                portal, matches = candidate, matches + 1
            end
        end
        if matches == 0 then return fail("retreat_portal_missing") end
        if matches ~= 1 then return fail("retreat_portal_ambiguous") end
        if portal.malformed ~= nil or type(portal.index) ~= "number" or type(portal.x) ~= "number"
            or type(portal.y) ~= "number" or type(portal.type) ~= "number"
            or type(portal.target_map_id) ~= "number"
            or portal.script ~= nil and type(portal.script) ~= "string" then
            return fail("retreat_portal_invalid")
        end
        if portal.script ~= nil and portal.script ~= "" then return fail("retreat_portal_scripted") end
        if not ENTRANCE_TYPES[portal.type] then return fail("retreat_portal_invalid") end
        if portal.target_map_id ~= expected or portal.x ~= leg.x or portal.y ~= leg.y then
            return fail("retreat_portal_mismatch")
        end
    end
    local function try_other_exit(reason)
        -- Once a transition may have been issued, no different exit may be
        -- tried until the actual destination is known. A grounded observation
        -- is required before invalidating any untriggered exit.
        if s.retreat or s.portal_wait or s.rope_portal_armed or world.character.on_ground ~= true then return fail(reason) end
        s.alternatives = s.alternatives or alternate_exits(s, context.scene.terrain.portals)
        local index = (s.alternate_index or 0) + 1
        local alternate = s.alternatives[index]
        if not alternate then return fail(reason) end
        p.stop("owned")
        s.alternate, s.alternate_index = alternate, index
        s.path, s.platform_wait, s.rope_portal, s.portal_settling = nil, nil, nil, nil
        s.mover = move.new(s.graph)
        local event = {index = s.index, map_id = world.map_id, rejected = leg.portal,
            portal = alternate.portal, to = alternate.to, reason = reason}
        io_module.event(context, "travel/exit_alternate", event)
        return "running"
    end
    local function retry(reason)
        p.stop("owned")
        if (s.retries or 0) >= 1 then return fail(reason) end
        local edge = s.path and s.mover and s.mover.edges[s.mover.index]
        if edge and edge.from and edge.to then
            s.blocked = s.blocked or {}
            local key = tostring(edge.from) .. ":" .. tostring(edge.to)
            s.blocked[key] = true
            context.game.log("retry blocking edge " .. key)
        end
        s.retries, s.started = (s.retries or 0) + 1, now
        s.graph, s.mover, s.path, s.portal_wait, s.platform_wait = nil, nil, nil, nil, nil
        context.game.log(string.format("leg %d retry: %s", s.index, reason))
        return "running", nil, {kind = "retry", index = s.index, reason = reason}
    end
    if s.portal_wait then
        if s.generation and s.generation ~= world.scene_generation then return fail("portal_result_unconfirmed") end
        if dialog_open or now - s.portal_wait >= 0.2 then p.stop("owned") end
        if now - s.portal_wait >= 3 then
            return fail(s.rope_portal and "rope_portal_timeout" or "portal_timeout")
        end
        return "running"
    end
    if s.rope_portal_armed then
        if not s.path then return fail("rope_portal_result_unconfirmed") end
        if now - s.started > 120 then return fail("rope_portal_timeout") end
        if dialog_open then p.stop("owned"); return "running" end
    end
    if now - s.started > 120 then return retry("timeout") end
    if s.rope_start and s.rope_start.generation ~= world.scene_generation then
        return fail("rope_start_scene_changed")
    end
    if s.generation and s.generation ~= world.scene_generation then
        if s.edge_recovery and s.edge_recovery.terminal then return fail("runup_landing_identity_changed") end
        if s.rope_portal_armed then return fail("rope_portal_result_unconfirmed") end
        s.edge_retries, s.edge_retry_wait, s.edge_recovery = nil, nil, nil
        s.graph, s.mover, s.path, s.blocked, s.portal_settling = nil, nil, nil, nil, nil
        s.rope_portal, s.rope_portal_armed = nil, nil
        s.alternate, s.alternatives, s.alternate_index = nil, nil, nil
        s.portal_origin,s.reciprocal_entry,s.reciprocal_settling=nil,nil,nil
        leg = original
    end
    if not s.graph then
        if context.scene.terrain.status ~= "available" then return retry("terrain_unavailable") end
        local graph, reason = terrain.build(context.scene.terrain.navigation)
        if not graph then return retry(reason or "terrain_unavailable") end
        shortcut.attach(graph, world.map_id, context.scene.terrain.portals)
        s.graph, s.mover, s.generation = graph, move.new(graph), world.scene_generation
    end
    -- 已规划的跳跃、下落和攀绳途中可能不命中任何平台；继续由移动器完成该边。
    if s.path then
        local edge = s.mover.edges[s.mover.index]
        local c = world.character
        if s.rope_portal and s.mover.on_rope and edge and edge.kind == "rope_climb"
            and edge.rope_index == s.rope_portal.index and math.abs(c.x - leg.x) <= 25
            and c.y - leg.y >= -100 and c.y - leg.y <= 60 then
            -- Climbing up through the hidden portal may transition before the
            -- final rope edge completes; only the expected destination counts.
            s.rope_portal_armed = true
        end
        local old_index = s.mover.index
        local status, reason = move.step(s.mover, context, world)
        if edge and edge.kind == "portal" and status ~= "failed"
            and (status == "done" or s.mover.index ~= old_index) then
            io_module.event(context, "travel/shortcut_confirmed", {map_id=world.map_id,
                generation=world.scene_generation, shortcut_id=edge.shortcut_id,
                source=edge.name, target=edge.target_name, x=c.x, y=c.y})
        end
        local platform_edge = edge and (edge.kind == "walk" or edge.kind == "step" or edge.kind == "jumpup"
            or edge.kind == "horizontal_jump" or edge.kind == "downjump" or edge.kind == "drop"
            or edge.kind == "rope_leave")
        if status ~= "failed" and platform_edge and (status == "done" or s.mover.index ~= old_index) then
            local actual, actual_match
            if c.on_ground == true then actual, actual_match = terrain.platform_at(s.graph, c.x, c.y, 20, true) end
            if not actual or actual ~= edge.to then
                status, reason = "failed", "landing_mismatch"
                local source = s.graph.platforms and s.graph.platforms[edge.from]
                local target = s.graph.platforms and s.graph.platforms[edge.to]
                s.mover.last_failure = {kind=edge.kind,from=edge.from,to=edge.to,x=edge.x,
                    destination=edge.destination,rise=edge.rise,provenance=edge.provenance,
                    source_left=source and source.left,source_right=source and source.right,
                    target_left=target and target.left,target_right=target and target.right,
                    phase="edge_complete",reason=reason,
                    launch_x=s.mover.launch_x,launch_y=s.mover.launch_y,launch_speed=s.mover.launch_speed,
                    launch_source=s.mover.launch_source,launch_min_speed=s.mover.runup_min_speed,
                    jump_hp_loss=s.mover.jump_hp_loss,
                    launch_direction=s.mover.runup_direction,launch_contract_source=s.mover.runup_contract_source,
                    launch_model_speed=s.mover.runup_model_speed,
                    launch_model_jump_height=s.mover.runup_model_jump_height,
                    runup_target=s.mover.runup_target,runup_launch_x=s.mover.runup_launch_x,
                    runup_distance=s.mover.runup_target and s.mover.runup_launch_x
                        and math.abs(s.mover.runup_launch_x-s.mover.runup_target) or nil,
                    runup_available_distance=s.mover.runup_available_distance,
                    launch_velocity_x=s.mover.launch_velocity_x,
                    launch_velocity_y=s.mover.launch_velocity_y,
                    landing_x=c.x,landing_y=c.y,landing_platform=actual,
                    landing_distance=actual_match and actual_match.distance,
                    landing_ambiguous=actual_match and actual_match.ambiguous,
                    landing_candidates=actual_match and actual_match.candidates,on_ground=c.on_ground,
                    velocity_x=context.game.character.physics and context.game.character.physics.velocity
                        and context.game.character.physics.velocity.x,
                    velocity_y=context.game.character.physics and context.game.character.physics.velocity
                        and context.game.character.physics.velocity.y}
            end
        end
        if status == "failed" then
            local failure = s.mover.last_failure
            if not s.rope_portal and edge and edge.kind == "drop" and reason == "landing_mismatch"
                and c.on_ground == true and failure and failure.phase == "wait"
                and failure.landing_platform == edge.to then
                -- 已抵达目标平台，但偏离原落点；从实际坐标重新规划，不接着执行旧路径。
                p.stop("owned")
                s.path, s.edge_retry_wait = nil, now
                s.edge_recovery = {expected=edge.to, from=edge.from, kind=edge.kind, phase="wait"}
                context.game.log(string.format("travel replan from off-target drop landing %d:%d", edge.from, edge.to))
                io_module.event(context, "travel/edge_failed", edge_failure_data(reason, failure))
                return "running", nil, {kind="edge/retry", index=s.index, reason=reason, edge=failure}
            end
            local jump_edge = edge and (edge.kind == "jumpup" or edge.kind == "horizontal_jump")
            local interrupted_runup = jump_edge and c.on_ground == false and reason == "runup_unavailable"
                and failure and failure.detail == "runup_airborne"
            local unsubmitted_source_mismatch = jump_edge and reason == "runup_unavailable" and failure
                and failure.detail == "source_mismatch"
                and (failure.phase == "directional_prepare" or failure.phase == "directional_runup")
                and failure.launch_source == nil and c.on_ground == true
            if unsubmitted_source_mismatch then
                local actual, match = terrain.platform_at(s.graph, c.x, c.y, 20, true)
                unsubmitted_source_mismatch = actual ~= nil and actual ~= edge.from and match and not match.ambiguous
            end
            interrupted_runup = interrupted_runup or unsubmitted_source_mismatch
            -- A wrong landing plus HP loss after submitting this jump is not a
            -- clean test of the edge, even though HP alone cannot identify the cause.
            local interrupted_jump = jump_edge and reason == "landing_mismatch" and failure
                and failure.launch_source == "jump_command" and failure.jump_hp_loss
            -- A walk-off cannot launch upward while still before the lip and moving away from it.
            local interrupted_drop = edge and edge.kind == "drop" and reason == "landing_mismatch" and failure
                and type(edge.x) == "number" and failure.launch_source == "airborne_observation" and failure.launch_x
                and failure.launch_velocity_x and failure.launch_velocity_y and failure.launch_velocity_y < 0
                and (edge.destination - edge.x) * (edge.x - failure.launch_x) > 0
                and (edge.destination - edge.x) * failure.launch_velocity_x < 0
            local detached_rope = edge and edge.kind == "rope_climb" and reason == "rope_mismatch"
                and c.on_ground == false and failure and failure.phase == "climb" and math.abs(c.x - edge.x) > 10
            local failed_rope_grab = edge and edge.kind == "rope_grab"
                and (reason == "rope_source_mismatch" or reason == "rope_grab_failed")
            local interrupted_grab = failed_rope_grab
                and (reason == "rope_source_mismatch" or not (failure and failure.grab_attempted))
            local interrupted = interrupted_runup or interrupted_jump or interrupted_drop or detached_rope or interrupted_grab
            if edge and not s.rope_portal_armed
                and (failed_rope_grab or not s.rope_portal and (interrupted
                    or (reason == "landing_mismatch" or reason == "no_progress"
                        or reason == "downjump_unavailable" or reason == "timeout")
                    and (edge.kind == "horizontal_jump" or edge.kind == "drop" or edge.kind == "downjump"
                        or reason == "landing_mismatch" and platform_edge)))
                and type(edge.from) == "number" and type(edge.to) == "number"
                and (s.edge_retries or 0) < 4 then
                p.stop("owned")
                local key
                if interrupted then
                    -- 动作未提交或可能被打断，不能据此禁用这条边。
                    local evidence = interrupted_jump and string.format(" hp=%d->%d", interrupted_jump.hp_before,
                        interrupted_jump.hp_after) or ""
                    context.game.log(string.format("travel replan after interrupted %s %d:%d%s",
                        edge.kind, edge.from, edge.to, evidence))
                else
                    s.blocked = s.blocked or {}
                    key = edge.kind == "downjump" and string.format("%d:%d", edge.from, edge.to)
                        or string.format("%d:%d:%s", edge.from, edge.to, edge.kind)
                    if s.blocked[key] then return fail(reason) end
                    s.blocked[key] = true
                    context.game.log("travel replan blocking " .. key .. " reason=" .. reason)
                end
                s.edge_retries = (s.edge_retries or 0) + 1
                s.path, s.edge_retry_wait = nil, now
                s.edge_recovery = {expected=edge.to, from=edge.from, kind=edge.kind, rope_grab=failed_rope_grab,
                    grab_rope=interrupted_grab and edge.rope_index or nil, require_unique=unsubmitted_source_mismatch,
                    x=c.x, y=c.y, stable_since=now, phase=(interrupted or s.rope_portal) and "wait" or "observe"}
                io_module.event(context, "travel/edge_failed",
                    edge_failure_data(reason, s.mover.last_failure, key, s.edge_retries))
                return "running", nil, {kind="edge/retry", index=s.index, reason=reason,
                    edge=s.mover.last_failure, blocked=key, attempt=s.edge_retries}
            end
            if jump_edge and edge.kind == "horizontal_jump" and reason == "runup_unavailable"
                and failure and failure.detail == "runup_airborne" and failure.phase == "directional_runup"
                and c.on_ground == false and failure.launch_source == nil and failure.jump_submitted ~= true
                and type(edge.from)=="number" and type(edge.to)=="number"
                and s.graph.platforms and s.graph.platforms[edge.from] and s.graph.platforms[edge.to]
                and (s.edge_retries or 0) >= 4 and not s.retreat and not s.rope_portal
                and not s.rope_portal_armed and type(world.scene_generation) == "number"
                and s.generation == world.scene_generation then
                p.stop("owned"); p.jump(false)
                s.path, s.edge_retry_wait = nil, now
                s.edge_recovery = {terminal=true, require_unique=true, expected=edge.to, from=edge.from,
                    kind=edge.kind, generation=world.scene_generation, started=now,
                    x=c.x, y=c.y, stable_since=now}
                context.game.log("travel waiting for a unique grounded landing after exhausted interrupted runup")
                return "running", nil, {kind="edge/landing_wait", index=s.index, reason=reason}
            end
            if interrupted_jump and (s.edge_retries or 0) >= 4 then
                reason = "jump_recovery_exhausted"
            end
            if s.mover.last_failure then
                io_module.event(context, "travel/edge_failed", edge_failure_data(reason, s.mover.last_failure))
            end
            if reason == "landing_mismatch" or reason == "no_progress" or reason == "downjump_unavailable" then
                return try_other_exit(reason)
            end
            return fail(reason or "move_failed")
        end
        if status == "done" then
            if s.rope_portal then
                if not s.mover.on_rope or s.mover.rope_index ~= s.rope_portal.index
                    or c.on_ground ~= false or math.abs(c.x - leg.x) > 10 or math.abs(c.y - leg.y) > 6 then
                    return fail("rope_portal_position_unconfirmed")
                end
                if not move.await_vertical(context) then return "running" end
                p.stop("owned")
                if not p.move("up", "protected") then return fail("rope_portal_input_failed") end
                s.rope_portal_armed, s.portal_wait = true, now
            end
            s.path = nil
        end
        return "running"
    end
    local c = world.character
    local platform
    if s.edge_retry_wait then
        local recovery = s.edge_recovery or {phase="observe",x=c.x,y=c.y,stable_since=now}
        s.edge_recovery = recovery
        local actual, match = terrain.platform_at(s.graph, c.x, c.y, 20, recovery.rope_grab == true or recovery.require_unique)
        local landed = c.on_ground == true and actual
        if recovery.require_unique and (not match or match.ambiguous) then landed = nil end
        local candidates = match and match.candidates
        if recovery.rope_grab and candidates and candidates[2]
            and math.abs(candidates[1].distance - candidates[2].distance) < 0.001 then landed = nil end
        local physics = context.game.character and context.game.character.physics
        local velocity = physics and physics.velocity or {}
        local function report(phase, rope)
            io_module.event(context, "travel/airborne_recovery", {index=s.index,map=world.map_id,
                phase=phase,actual_platform=actual,expected_platform=recovery.expected,
                on_ground=c.on_ground,on_rope=recovery.on_rope or false,rope=rope,
                x=c.x,y=c.y,velocity_x=velocity.x,velocity_y=velocity.y})
        end
        if recovery.terminal then
            p.stop("owned"); p.jump(false)
            if recovery.generation ~= world.scene_generation or world.map_id ~= s.legs[s.index].map then
                return fail("runup_landing_identity_changed")
            end
            if now-recovery.started>=1 then
                report("terminal_landing_unconfirmed",recovery.rope_index)
                return fail("runup_landing_unconfirmed")
            end
            if landed then
                if recovery.platform ~= landed or math.abs(c.x-recovery.x)>2 or math.abs(c.y-recovery.y)>2 then
                    recovery.platform,recovery.x,recovery.y,recovery.stable_since=landed,c.x,c.y,now
                elseif now-recovery.stable_since>=0.3 then
                    report("terminal_grounded",recovery.rope_index)
                    return fail(landed == recovery.from and "runup_interrupted_landed_source"
                        or "runup_recovery_exhausted")
                end
            else
                recovery.platform,recovery.stable_since=nil,nil
            end
            return "running"
        end
        if landed then
            p.stop("owned"); p.jump(false); report("grounded",recovery.rope_index)
            s.edge_retry_wait, s.edge_recovery, platform = nil, nil, landed
        elseif now - s.edge_retry_wait >= (recovery.rope_grab and 3 or 10) then
            p.stop("owned"); p.jump(false); report("airborne_unrecoverable",recovery.rope_index)
            return fail(recovery.rope_grab and "rope_replan_not_grounded" or "airborne_unrecoverable")
        elseif recovery.phase == "wait" and recovery.grab_rope and not s.rope_portal
            and c.on_ground == false and c.on_rope == true then
            -- A grab may attach before the mover observes it. Do not equate
            -- that attachment with a landing or retry the old grab. Only Down
            -- on the uniquely verified rope, within the original wait budget.
            local matched
            for _, rope in ipairs(s.graph.ropes or {}) do
                if math.abs(c.x-rope.x)<=6 and c.y>=math.min(rope.y1,rope.y2)-5
                    and c.y<=math.max(rope.y1,rope.y2)+5 then
                    if matched then matched=nil; break end
                    matched=rope
                end
            end
            if not matched or matched.index~=recovery.grab_rope then
                p.stop("owned")
            else
                if not recovery.on_rope then
                    recovery.on_rope,recovery.rope_index=true,matched.index
                    report("descend_confirmed_grab",matched.index)
                end
                if not p.move("down") then return fail("airborne_recovery_input_failed") end
            end
            return "running"
        elseif recovery.phase == "observe" then
            p.stop("owned")
            if math.abs(c.x-recovery.x)>2 or math.abs(c.y-recovery.y)>2 then
                recovery.x,recovery.y,recovery.stable_since=c.x,c.y,now
            elseif now-recovery.stable_since>=0.6 then
                local matched, ambiguous
                for _,rope in ipairs(s.graph.ropes or {}) do
                    if math.abs(c.x-rope.x)<=6 and c.y>=math.min(rope.y1,rope.y2)-5
                        and c.y<=math.max(rope.y1,rope.y2)+5 then
                        if matched then ambiguous=true else matched=rope end
                    end
                end
                if matched and not ambiguous then
                    recovery.phase,recovery.started,recovery.rope_index,recovery.start_y = "down",now,matched.index,c.y
                    recovery.last_y,recovery.last_time,recovery.down_steps = c.y,now,0
                    report("probe_down",matched.index)
                    if not p.move("down") then return fail("airborne_recovery_input_failed") end
                end
            end
            return "running"
        elseif recovery.phase == "down" then
            local dy, dt = c.y-recovery.last_y, now-(recovery.last_time or now)
            -- Rope movement is near 100px/s; ordinary falling can also move
            -- down, so a direction alone is not evidence of attachment.
            if dy > 0.5 and dt > 0 and dy >= 55*dt and dy <= 145*dt
                and math.abs(c.x-recovery.x)<=6 then
                recovery.down_steps=recovery.down_steps+1
            elseif math.abs(dy)>0.5 then recovery.down_steps=0 end
            if dy ~= 0 then recovery.last_y,recovery.last_time=c.y,now end
            if recovery.down_steps>=2 and not recovery.on_rope then
                recovery.on_rope=true; report("climb_confirmed",recovery.rope_index)
            end
            if not recovery.on_rope and now-recovery.started>=1.2 then
                p.stop("owned");recovery.phase,recovery.started="up",now
                report("probe_up",recovery.rope_index)
                if not p.move("up") then return fail("airborne_recovery_input_failed") end
            elseif not p.move("down") then return fail("airborne_recovery_input_failed") end
            return "running"
        elseif recovery.phase == "up" then
            if now-recovery.started>=0.3 then
                if not p.move("up") or not p.jump() then return fail("airborne_recovery_input_failed") end
                recovery.phase,recovery.started="jump",now
                report("probe_jump",recovery.rope_index)
            elseif not p.move("up") then return fail("airborne_recovery_input_failed") end
            return "running"
        elseif recovery.phase == "jump" then
            if now-recovery.started>=0.3 then p.stop("owned");p.jump(false);recovery.phase="wait" end
            return "running"
        else
            p.stop("owned")
            return "running"
        end
    end
    platform = platform or terrain.platform_at(s.graph, c.x, c.y, 20)
    local target, stand_x, other_platforms
    local stands = terrain.portal_stands(s.graph, leg.x, leg.y)
    local lith_east_stand = world.map_id == 104000000 and leg.portal == "east00"
        and leg.x == 5247 and leg.y == 584 and expected == 104000100
    if lith_east_stand then
        local doors, door_count = context.scene.terrain.portals, 0
        local door
        for _, candidate in ipairs(doors or {}) do
            if candidate.name == leg.portal then door, door_count = candidate, door_count + 1 end
        end
        if door_count ~= 1 or door.malformed ~= nil or door.index ~= 34 or door.type ~= 2
            or door.x ~= 5247 or door.y ~= 584 or door.target_map_id ~= 104000100
            or door.target_name ~= "west00" or door.script ~= nil and door.script ~= "" then
            return fail("portal_stand_geometry_unconfirmed")
        end
        local upper, upper_match = terrain.platform_at(s.graph, 5247, 497, 1, true)
        local lower, lower_match = terrain.platform_at(s.graph, 5247, 587, 1, true)
        if not upper or not upper_match or upper_match.ambiguous or upper_match.height ~= 497
            or not lower or not lower_match or lower_match.ambiguous or lower_match.height ~= 587
            or upper == lower then return fail("portal_stand_geometry_unconfirmed") end
        if #stands ~= 2 then return fail("portal_stand_geometry_unconfirmed") end
        local filtered = {}
        for _, point in ipairs(stands) do
            if point.x == 5247 and point.index == lower then filtered[#filtered + 1] = point end
        end
        if #filtered ~= 1 then return fail("portal_stand_geometry_unconfirmed") end
        stands = filtered
    end
    local goal_x = s.graph.shortcuts and #s.graph.shortcuts > 0 and {} or nil
    for _, point in ipairs(stands) do
        if goal_x then goal_x[point.index] = point.x end
        if point.index == platform then
            target, stand_x = platform, point.x
            break
        elseif not target then
            target = point.index
        else
            other_platforms = other_platforms or {[target] = 1}
            other_platforms[point.index] = 2
        end
    end
    if s.alternate and not target then return try_other_exit("exit_platform_unavailable") end
    if not target then
        local matched
        for _, rope in ipairs(s.graph.ropes or {}) do
            if math.abs(rope.x - leg.x) <= 10 and leg.y >= math.min(rope.y1, rope.y2)
                and leg.y <= math.max(rope.y1, rope.y2) then
                if matched then return try_other_exit("rope_portal_ambiguous") end
                matched = rope
            end
        end
        if not matched then return try_other_exit("exit_platform_unavailable") end
        s.rope_portal = matched
    end
    if s.rope_start then
        local handoff = s.rope_start
        if c.on_ground == true then
            p.stop("owned")
            local actual, match = terrain.platform_at(s.graph, c.x, c.y, 20, true)
            if c.on_rope ~= false or actual ~= handoff.platform or not match or match.ambiguous
                or math.abs(c.x - handoff.x) > 6 or c.y < handoff.bottom
                or match.height < handoff.bottom or math.abs(match.height - handoff.height) > 6 then
                return fail("rope_start_landing_unconfirmed")
            end
            io_module.event(context, "travel/rope_start", {phase="grounded",map=world.map_id,map_id=world.map_id,
                index=s.index,rope=handoff.rope,platform=actual,x=c.x,y=c.y})
            s.rope_start, platform = nil, actual
        elseif now >= handoff.deadline then
            return fail("rope_start_timeout")
        elseif c.on_rope == true and c.on_ground == false then
            if handoff.released then return fail("rope_start_attachment_changed") end
            local matched
            for _, rope in ipairs(s.graph.ropes or {}) do
                if math.abs(c.x - rope.x) <= 6 and c.y >= math.min(rope.y1, rope.y2) - 5
                    and c.y <= math.max(rope.y1, rope.y2) + 5 then
                    if matched then return fail("rope_start_position_ambiguous") end
                    matched = rope
                end
            end
            if not matched or matched.index ~= handoff.rope then return fail("rope_start_position_mismatch") end
            return "running"
        else
            p.stop("owned")
            handoff.released = true
            return "running"
        end
    elseif target and not s.rope_portal
        and type(world.scene_generation) == "number" and s.generation == world.scene_generation
        and not s.platform_wait and not s.edge_retry_wait and not s.edge_recovery and not s.rope_start_used
        and s.retries == nil and s.edge_retries == nil and not s.alternate and not s.blocked then
        -- Consume the startup observation even when it is grounded, unknown, or
        -- otherwise ineligible. A later knockback must not become a new handoff.
        if c.on_rope == true and c.on_ground == false then
            local matched, ambiguous
            for _, rope in ipairs(s.graph.ropes or {}) do
                if math.abs(c.x - rope.x) <= 6 and c.y >= math.min(rope.y1, rope.y2) - 5
                    and c.y <= math.max(rope.y1, rope.y2) + 5 then
                    if matched then ambiguous = true else matched = rope end
                end
            end
            if matched and not ambiguous then
                local bottom = math.max(matched.y1, matched.y2)
                local remaining = bottom - c.y
                local landing, match = terrain.platform_at(s.graph, matched.x, bottom, 6, true)
                if remaining >= 0 and remaining <= s.graph.model.rope_grab and landing and match
                    and not match.ambiguous and match.height >= bottom then
                    -- Bound the whole accepted near-tail range at the same
                    -- conservative 55px/s rope speed used by airborne recovery.
                    local budget = (s.graph.model.rope_grab + 6) / 55 + 0.5
                    if not move.await_vertical(context) then return "running" end
                    p.stop("owned")
                    if not p.move("down", "protected") then return fail("rope_start_input_failed") end
                    s.rope_start_used = true
                    s.rope_start = {rope=matched.index,x=matched.x,bottom=bottom,platform=landing,
                        height=match.height,generation=world.scene_generation,deadline=now+budget}
                    io_module.event(context, "travel/rope_start", {phase="descend",map=world.map_id,map_id=world.map_id,
                        index=s.index,rope=matched.index,platform=landing,x=c.x,y=c.y})
                    return "running"
                end
            end
        end
        s.rope_start_used = true
    end
    if not platform or c.on_ground ~= true then
        p.stop("owned")
        s.portal_settling,s.reciprocal_settling = nil,nil
        s.platform_wait = s.platform_wait or now
        if now - s.platform_wait >= 3 then
            s.platform_wait = nil
            if s.rope_portal then return fail("rope_portal_start_not_grounded") end
            return retry("platform_unavailable")
        end
        return "running"
    end
    s.platform_wait = nil
    local dx = stand_x and stand_x - c.x
    -- Once the direction is released, tolerate a small inertial drift inside
    -- the same activation window instead of immediately reversing direction.
    if platform == target and in_portal_range(c.x, c.y, leg)
        and math.abs(dx) <= (s.portal_settling and 16 or 6) then
        local matched
        for _, portal in ipairs(context.scene.terrain.portals or {}) do
            if portal.type ~= 0 and portal.x and portal.y and in_portal_range(c.x, c.y, portal) then
                if matched or portal.name ~= leg.portal or portal.x ~= leg.x or portal.y ~= leg.y then
                    s.reciprocal_settling=nil
                    return try_other_exit("portal_activation_ambiguous")
                end
                matched = portal
            end
        end
        if not move.await_vertical(context) then return "running" end
        p.stop("owned")
        local actor = context.game.character
        local velocity = actor.physics and actor.physics.velocity or actor.velocity
        local vx = velocity and velocity.x
        if s.reciprocal_settling and (type(vx)~="number" or math.abs(vx)>=1) then
            s.reciprocal_settling=nil
        end
        if (vx == nil or math.abs(vx) >= 1) and not s.portal_settling then
            s.portal_settling = now
            return "running"
        end
        if s.portal_settling and (now - s.portal_settling < 0.15 or vx and math.abs(vx) >= 1) then
            return "running"
        end
        local entry=s.reciprocal_entry
        local reciprocal=entry and not s.retreat and not s.alternate and not s.rope_portal
            and not s.rope_portal_armed and entry.map==world.map_id and expected==entry.source_map
            and type(entry.generation)=="number" and type(world.scene_generation)=="number"
            and entry.generation==world.scene_generation and matched and matched.type==2
            and matched.malformed==nil and (matched.script==nil or matched.script=="") and matched.name==entry.target_name
            and matched.target_map_id==entry.source_map and matched.target_name==entry.source_name
        if reciprocal then
            if c.on_ground~=true or type(vx)~="number" or math.abs(vx)>=1 then
                s.reciprocal_settling=nil
                return "running"
            end
            if not s.reciprocal_settling then s.reciprocal_settling=now;return "running" end
            if now-s.reciprocal_settling<0.9 then return "running" end
            io_module.event(context,"travel/reciprocal_portal_settled",{source_map=entry.source_map,
                source_name=entry.source_name,target_name=entry.target_name,map=world.map_id,
                generation=world.scene_generation,delay=now-s.reciprocal_settling,portal=matched.name})
            s.reciprocal_entry,s.reciprocal_settling=nil,nil
        elseif s.reciprocal_settling then
            s.reciprocal_settling=nil
        end
        if not p.move("up", "protected") then return fail("portal_input_failed") end
        if matched and matched.malformed==nil and matched.type==2 and (matched.script==nil or matched.script=="")
            and matched.target_map_id==expected and type(matched.target_name)=="string"
            and matched.target_name~="" and expected~=world.map_id and not s.retreat
            and not s.alternate and not s.rope_portal and not s.rope_portal_armed then
            s.portal_origin={map=world.map_id,generation=world.scene_generation,name=matched.name,
                target_map=matched.target_map_id,target_name=matched.target_name}
        else
            s.portal_origin=nil
        end
        s.portal_wait, s.portal_settling = now, nil
        return "running"
    end
    s.portal_settling,s.reciprocal_settling = nil,nil
    if platform == target then
        if math.abs(dx) < 0.5 then return try_other_exit("portal_outside_range") end
        s.path = nil
        -- Walking to the portal is an exclusive phase: a prior up intent or
        -- a jump from the completed path must not survive the horizontal set.
        p.stop("owned")
        p.move(dx > 0 and "right" or "left")
        return "running"
    end
    if not s.path then
        local movement = context.game.character.movement or { max_speed = 125, max_jump_height = 77 }
        local rejections = {}
        local avoid_rope_portals
        if not s.retreat and not s.alternate and not s.rope_portal and not s.rope_portal_armed then
            local portals=context.scene.terrain.portals or {}
            local goal_matches,index_counts,risk_portals=0,{},{}
            for _,door in ipairs(portals) do
                if door.type==3 and door.index~=nil then
                    index_counts[door.index]=(index_counts[door.index] or 0)+1
                end
                if door.name==leg.portal and door.x==leg.x and door.y==leg.y
                    and door.target_map_id==expected and door.type~=0 and door.malformed==nil
                    and (door.script==nil or door.script=="") then goal_matches=goal_matches+1 end
            end
            if goal_matches==1 then
                for _,door in ipairs(portals) do
                    if door.type==3 and door.malformed==nil and (door.script==nil or door.script=="")
                        and type(door.index)=="number" and index_counts[door.index]==1
                        and type(door.x)=="number" and type(door.y)=="number"
                        and not (door.name==leg.portal and door.x==leg.x and door.y==leg.y
                            and door.target_map_id==expected) then
                        risk_portals[#risk_portals+1]={x=door.x,y=door.y}
                    end
                end
                if #risk_portals>0 then avoid_rope_portals=risk_portals end
            end
        end
        local options = {speed = movement.max_speed, max_jump_height = movement.max_jump_height,
            blocked = s.blocked or {}, avoid_rope_portals=avoid_rope_portals,
            target_platforms = other_platforms, start_x = c.x, goal_x = goal_x,
            rope_target = s.rope_portal and {index = s.rope_portal.index, y = leg.y} or nil,
            drop_policy = "conservative", drop_rejections = rejections}
        local single_target = not other_platforms and target or nil
        local edges, reason, selected, filtered_rope_portal_edges = terrain.plan(s.graph, platform, single_target, options)
        if (not edges or #edges==0) and reason=="no_path" and (filtered_rope_portal_edges or 0)>0 then
            rejections.count,rejections.first=nil,nil
            options.recover_blocked_downjumps=true
            edges,reason,selected=terrain.plan(s.graph,platform,single_target,options)
            options.recover_blocked_downjumps=nil
        end
        if other_platforms and selected then target = selected end
        if world.map_id == 106010100 and not s.retreat and not s.rope_portal and not s.rope_portal_armed
            and leg.portal == "dun00" and leg.x == 3109 and leg.y == 128 and expected == 105040000 and edges then
            for _, candidate in ipairs(edges) do
                local launch = candidate.directional_launch
                local source, landing = launch and launch.source, launch and launch.target
                if launch and source and landing and candidate.kind == "horizontal_jump" and candidate.provenance == "derived_horizontal"
                    and source.platform == candidate.from and landing.platform == candidate.to
                    and candidate.from ~= candidate.to and candidate.x == 1696
                    and candidate.destination == 1724 and candidate.rise == 0
                    and launch.mode == "horizontal_jump" and launch.sign == 1
                    and source.left == 1536 and source.right == 1704
                    and source.y == -475 and landing.left == 1716 and landing.right == 1884 and landing.y == -475
                    and launch.start_x == 1596 and launch.launch_x == 1696
                    and launch.model_speed == 125 and launch.min_speed == 100
                    and launch.runup_distance == 100 and launch.window_before == 8
                    and launch.window_after == 4 then
                    launch.start_x, launch.runup_distance = 1654, 42
                    io_module.event(context, "travel/trap_runup_adjusted", {map_id=world.map_id,
                        generation=world.scene_generation,from=candidate.from,to=candidate.to,old_start_x=1596,new_start_x=1654,
                        launch_x=1696,runup_distance=42,trap_left=1614,trap_right=1620})
                end
            end
        end
        if rejections.count then
            io_module.event(context, "drop_rejected_unproven", {map_id = world.map_id,
                from = platform, to = target, count = rejections.count, first = rejections.first})
        end
        if not edges or #edges == 0 then
            if reason and reason ~= "no_path" then return fail(reason) end
            if s.rope_portal then return try_other_exit("rope_portal_no_path") end
            return try_other_exit(rejections.count and "no_path:drop_rejected_unproven" or "no_path")
        end
        local ok, set_reason = move.set_path(s.mover, edges)
        if not ok then return retry(set_reason or "no_path") end
        s.path = true
        context.game.log(string.format("leg %d/%d map=%d plan %d edge(s) -> portal %s", s.index, #s.legs,
            leg.map, #edges, tostring(leg.portal)))
        return "running", nil, {kind = "plan", index = s.index, map = leg.map, portal = leg.portal, edges = #edges}
    end
    local status, reason = move.step(s.mover, context, world)
    if status == "failed" then return retry(reason or "move_failed") end
    if status == "done" then s.path = nil end
    return "running"
end


return M
