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

local function stop(s, context, preserve_action, preserve_portal_confirmation)
    if preserve_action then
        context.game.player.move(nil)
        if s.mover and s.mover.jump_held then context.game.player.jump(false) end
    else
        context.game.player.stop()
    end
    s.graph, s.mover, s.path, s.platform_wait, s.generation, s.blocked = nil, nil, nil, nil, nil, nil
    if not preserve_portal_confirmation then
        s.portal_wait, s.rope_portal, s.rope_portal_armed, s.suspended_at = nil, nil, nil, nil
    end
    s.pending_rope_retry, s.retry_platform = nil, nil
    s.edge_retries, s.edge_retry_wait, s.edge_recovery = nil, nil, nil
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
        p.stop()
        local edge = s.mover and s.mover.last_failure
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
    local leg = s.legs[s.index]
    if not leg then p.stop(); context.game.log("route complete"); return "done", nil, {kind = "done", index = s.index} end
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
            data.on_ground, data.velocity_x, data.velocity_y = edge.on_ground, edge.velocity_x, edge.velocity_y
        end
        return data
    end
    if s.suspended_at then
        local paused = math.max(0, now - s.suspended_at)
        if s.started then s.started = s.started + paused end
        if s.portal_wait then s.portal_wait = s.portal_wait + paused end
        s.suspended_at = nil
    end
    s.started = s.started or now
    local expected = s.legs[s.index + 1] and s.legs[s.index + 1].map or s.goal
    if world.map_id ~= leg.map then
        if (s.portal_wait or s.rope_portal_armed) and world.map_id == expected then
            p.stop()
            context.game.log(string.format("portal %s confirmed, leg %d/%d", tostring(leg.portal), s.index, #s.legs))
            local event = {kind = "portal/confirmed", index = s.index, map = world.map_id, portal = leg.portal}
            s.index, s.retries, s.started = s.index + 1, 0, now
            s.graph, s.mover, s.path, s.portal_wait, s.generation, s.blocked = nil, nil, nil, nil, nil, nil
            s.platform_wait, s.rope_portal, s.rope_portal_armed = nil, nil, nil
            s.edge_retries, s.edge_retry_wait, s.edge_recovery = nil, nil, nil
            return "running", nil, event
        end
        return fail("unexpected_map")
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
    local function retry(reason)
        p.stop()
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
    if now - s.started > 120 then return retry("timeout") end
    if s.portal_wait then
        if now - s.portal_wait >= 0.2 then p.stop() end
        if now - s.portal_wait >= 3 then
            if s.rope_portal then return fail("rope_portal_timeout") end
            return retry("portal_timeout")
        end
        return "running"
    end
    if s.generation and s.generation ~= world.scene_generation then
        s.edge_retries, s.edge_retry_wait, s.edge_recovery = nil, nil, nil
        s.graph, s.mover, s.path, s.blocked = nil, nil, nil, nil
        s.rope_portal, s.rope_portal_armed = nil, nil
    end
    if not s.graph then
        if context.scene.terrain.status ~= "available" then return retry("terrain_unavailable") end
        local graph, reason = terrain.build(context.scene.terrain.navigation)
        if not graph then return retry(reason or "terrain_unavailable") end
        shortcut.attach(graph, world.map_id, context.scene.terrain.portals)
        s.graph, s.mover, s.generation = graph, move.new(graph), world.scene_generation
    end
    if s.pending_rope_retry then
        p.stop()
        local c = world.character
        local actual = c.on_ground == true and terrain.platform_at(s.graph, c.x, c.y, 20)
        if actual then
            s.retry_platform, s.pending_rope_retry = actual, nil
            return retry("rope_source_mismatch")
        end
        if now - s.pending_rope_retry >= 3 then s.pending_rope_retry = nil; return fail("rope_replan_not_grounded") end
        return "running"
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
            if reason == "rope_source_mismatch" and c.on_ground == false then
                p.stop(); s.pending_rope_retry = now; return "running"
            end
            if (reason == "rope_source_mismatch" or reason == "rope_grab_failed") and c.on_ground == true then
                local actual = terrain.platform_at(s.graph, c.x, c.y, 20)
                if actual then
                    s.retry_platform = actual
                    context.game.log(string.format("rope replan reason=%s from=%s actual=%s to=%s",
                        reason, tostring(edge and edge.from), tostring(actual), tostring(edge and edge.to)))
                    return retry(reason)
                end
            end
            local failure = s.mover.last_failure
            if not s.rope_portal and edge and edge.kind == "drop" and reason == "landing_mismatch"
                and c.on_ground == true and failure and failure.phase == "wait"
                and failure.landing_platform == edge.to then
                -- 已抵达目标平台，但偏离原落点；从实际坐标重新规划，不接着执行旧路径。
                p.stop()
                s.path, s.edge_retry_wait = nil, now
                s.edge_recovery = {expected=edge.to, from=edge.from, kind=edge.kind, phase="wait"}
                context.game.log(string.format("travel replan from off-target drop landing %d:%d", edge.from, edge.to))
                io_module.event(context, "travel/edge_failed", edge_failure_data(reason, failure))
                return "running", nil, {kind="edge/retry", index=s.index, reason=reason, edge=failure}
            end
            local interrupted_runup = edge and (edge.kind == "jumpup" or edge.kind == "horizontal_jump")
                and c.on_ground == false and reason == "runup_unavailable" and failure and failure.detail == "runup_airborne"
            -- A walk-off cannot launch upward while still before the lip and moving away from it.
            local interrupted_drop = edge and edge.kind == "drop" and reason == "landing_mismatch" and failure
                and type(edge.x) == "number" and failure.launch_source == "airborne_observation" and failure.launch_x
                and failure.launch_velocity_x and failure.launch_velocity_y and failure.launch_velocity_y < 0
                and (edge.destination - edge.x) * (edge.x - failure.launch_x) > 0
                and (edge.destination - edge.x) * failure.launch_velocity_x < 0
            local detached_rope = edge and edge.kind == "rope_climb" and reason == "rope_mismatch"
                and c.on_ground == false and failure and failure.phase == "climb" and math.abs(c.x - edge.x) > 10
            local interrupted = interrupted_runup or interrupted_drop or detached_rope
            if not s.rope_portal and edge
                and (interrupted
                    or (reason == "landing_mismatch" or reason == "no_progress"
                        or reason == "downjump_unavailable" or reason == "timeout")
                    and (edge.kind == "horizontal_jump" or edge.kind == "drop" or edge.kind == "downjump"
                        or reason == "landing_mismatch" and platform_edge))
                and type(edge.from) == "number" and type(edge.to) == "number"
                and (s.edge_retries or 0) < 4 then
                p.stop()
                local key
                if interrupted then
                    -- 受击中断或脱绳，不证明原路径边不可达。
                    context.game.log(string.format("travel replan after interrupted %s %d:%d", edge.kind, edge.from, edge.to))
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
                s.edge_recovery = {expected=edge.to, from=edge.from, kind=edge.kind,
                    x=c.x, y=c.y, stable_since=now, phase=interrupted and "wait" or "observe"}
                io_module.event(context, "travel/edge_failed",
                    edge_failure_data(reason, s.mover.last_failure, key, s.edge_retries))
                return "running", nil, {kind="edge/retry", index=s.index, reason=reason,
                    edge=s.mover.last_failure, blocked=key, attempt=s.edge_retries}
            end
            if s.mover.last_failure then
                io_module.event(context, "travel/edge_failed", edge_failure_data(reason, s.mover.last_failure))
            end
            return fail(reason or "move_failed")
        end
        if status == "done" then
            s.path = nil
            if s.rope_portal then
                if not s.mover.on_rope or s.mover.rope_index ~= s.rope_portal.index
                    or c.on_ground ~= false or math.abs(c.x - leg.x) > 10 or math.abs(c.y - leg.y) > 6 then
                    return fail("rope_portal_position_unconfirmed")
                end
                p.stop()
                if not p.move("up") then return fail("rope_portal_input_failed") end
                s.rope_portal_armed, s.portal_wait = true, now
            end
        end
        return "running"
    end
    local c = world.character
    local platform
    if s.edge_retry_wait then
        local recovery = s.edge_recovery or {phase="observe",x=c.x,y=c.y,stable_since=now}
        s.edge_recovery = recovery
        local actual = terrain.platform_at(s.graph, c.x, c.y, 20)
        local landed = c.on_ground == true and actual
        local physics = context.game.character and context.game.character.physics
        local velocity = physics and physics.velocity or {}
        local function report(phase, rope)
            io_module.event(context, "travel/airborne_recovery", {index=s.index,map=world.map_id,
                phase=phase,actual_platform=actual,expected_platform=recovery.expected,
                on_ground=c.on_ground,on_rope=recovery.on_rope or false,rope=rope,
                x=c.x,y=c.y,velocity_x=velocity.x,velocity_y=velocity.y})
        end
        if landed then
            p.stop(); p.jump(false); report("grounded",recovery.rope_index)
            s.edge_retry_wait, s.edge_recovery, platform = nil, nil, landed
        elseif now - s.edge_retry_wait >= 10 then
            p.stop(); p.jump(false); report("airborne_unrecoverable",recovery.rope_index)
            return fail("airborne_unrecoverable")
        elseif recovery.phase == "observe" then
            p.stop()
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
                p.stop();recovery.phase,recovery.started="up",now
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
            if now-recovery.started>=0.3 then p.stop();p.jump(false);recovery.phase="wait" end
            return "running"
        else
            p.stop()
            return "running"
        end
    end
    if s.retry_platform then
        platform = terrain.platform_at(s.graph, c.x, c.y, 20)
        if platform ~= s.retry_platform then return fail("rope_replan_position_changed") end
        s.retry_platform = nil
    end
    platform = platform or terrain.platform_at(s.graph, c.x, c.y, s.graph.model.stand_height)
    local target = terrain.platform_at(s.graph, leg.x, leg.y, s.graph.model.stand_height)
    if not target then
        local matched
        for _, rope in ipairs(s.graph.ropes or {}) do
            if math.abs(rope.x - leg.x) <= 10 and leg.y >= math.min(rope.y1, rope.y2)
                and leg.y <= math.max(rope.y1, rope.y2) then
                if matched then return fail("rope_portal_ambiguous") end
                matched = rope
            end
        end
        if not matched then return retry("platform_unavailable") end
        s.rope_portal = matched
    end
    if not platform or (s.rope_portal and c.on_ground ~= true) then
        p.stop()
        s.platform_wait = s.platform_wait or now
        if now - s.platform_wait >= 3 then
            s.platform_wait = nil
            if s.rope_portal then return fail("rope_portal_start_not_grounded") end
            return retry("platform_unavailable")
        end
        return "running"
    end
    s.platform_wait = nil
    local dx = leg.x - c.x
    if platform == target and math.abs(dx) <= 6 then
        p.stop()
        p.move("up")
        s.portal_wait = now
        return "running"
    end
    if platform == target then
        s.path = nil
        -- Walking to the portal is an exclusive phase: a prior up intent or
        -- a jump from the completed path must not survive the horizontal set.
        p.stop()
        p.move(dx > 0 and "right" or "left")
        return "running"
    end
    if not s.path then
        local movement = context.game.character.movement or { max_speed = 125, max_jump_height = 77 }
        local rejections = {}
        local edges, reason = terrain.plan(s.graph, platform, target,
            { speed = movement.max_speed, max_jump_height = movement.max_jump_height, blocked = s.blocked or {},
                rope_target = s.rope_portal and {index = s.rope_portal.index, y = leg.y} or nil,
                drop_policy = "conservative", drop_rejections = rejections })
        if rejections.count then
            io_module.event(context, "drop_rejected_unproven", {map_id = world.map_id,
                from = platform, to = target, count = rejections.count, first = rejections.first})
        end
        if not edges or #edges == 0 then
            if s.rope_portal then return fail(reason == "no_path" and "rope_portal_no_path" or reason or "rope_portal_no_path") end
            return fail(reason == "no_path" and rejections.count and "no_path:drop_rejected_unproven" or reason or "no_path")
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
