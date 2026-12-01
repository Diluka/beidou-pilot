local M = {}

-- A rope/portal transfer may keep its Y intent for a bounded time. The
-- Runtime wakes blocked workers only after the previous direction drains.
function M.await_vertical(context)
    return not context.tick or not context.tick.await_slot or context.tick.await_slot("move_y")
end

function M.new(graph)
    return {graph = graph, status = "done"}
end

local function reset_edge_diagnostics(mover)
    mover.phase = nil
    mover.runup_failure_detail, mover.runup_target, mover.runup_observed_speed = nil, nil, nil
    mover.runup_min_speed, mover.runup_launch_speed, mover.runup_launch_at = nil, nil, nil
    mover.runup_lead, mover.runup_wall_x, mover.runup_wall_hit = nil, nil, nil
    mover.runup_sign, mover.runup_direction, mover.runup_launch_x = nil, nil, nil
    mover.runup_left, mover.runup_right = nil, nil
    mover.runup_window_before,mover.runup_window_after,mover.runup_window_after_effective=nil,nil,nil
    mover.runup_contract_source, mover.runup_available_distance, mover.runup_native_settle = nil, nil, nil
    mover.runup_model_speed, mover.runup_model_jump_height = nil, nil
    mover.rope_grab_start_phase, mover.rope_retry_platform, mover.rope_ground_up_attempted = nil, nil, nil
    mover.rope_drop_map, mover.rope_drop_generation, mover.rope_preattached = nil, nil, nil
    mover.launch_x, mover.launch_y, mover.launch_speed, mover.launch_source = nil, nil, nil, nil
    mover.launch_velocity_x, mover.launch_velocity_y = nil, nil
    mover.jump_previous_hp, mover.jump_hp_loss, mover.jump_launch_observation = nil, nil, nil
end

local function record_launch(mover, ctx, character, speed, source)
    local physics = ctx.game.character and ctx.game.character.physics
    local velocity = physics and physics.velocity
    mover.launch_x, mover.launch_y = character.x, character.y
    mover.launch_velocity_x = velocity and velocity.x or nil
    mover.launch_velocity_y = velocity and velocity.y or nil
    mover.launch_speed = speed or (type(mover.launch_velocity_x) == "number" and math.abs(mover.launch_velocity_x) or nil)
    mover.launch_source = source or "jump_command"
    mover.jump_previous_hp, mover.jump_hp_loss = character.hp, nil
end

local function directional_phase(phase)
    return phase == "directional_prepare" or phase == "directional_approach"
        or phase == "directional_settle" or phase == "directional_runup"
end

local function finite_number(value)
    return type(value)=="number" and value==value and math.abs(value)<math.huge
end

local function platform_height(platform,x)
    for index=1,#platform.segments,4 do
        local left,right,y1,y2=platform.segments[index],platform.segments[index+1],
            platform.segments[index+2],platform.segments[index+3]
        if x>=left and x<=right then
            return left==right and y1 or y1+(x-left)*(y2-y1)/(right-left)
        end
    end
end

local function directional_contract_valid(mover,edge,contract,complete)
    if type(contract)~="table" or contract.mode~=edge.kind
        or type(contract.source)~="table" or type(contract.target)~="table" then return false end
    local sign=edge.destination>edge.x and 1 or -1
    local direction=sign>0 and "right" or "left"
    if contract.source.platform~=edge.from or contract.source.x~=edge.x
        or contract.target.node~=edge.to or contract.target.x~=edge.destination
        or contract.sign~=sign or contract.direction~=direction
        or not finite_number(contract.model_speed) or contract.model_speed<=0
        or not finite_number(contract.model_jump_height) or contract.model_jump_height<=0 then return false end
    local platforms=mover.graph and mover.graph.platforms
    local source=platforms and platforms[edge.from]
    local source_y=source and platform_height(source,edge.x)
    if not source or not finite_number(source_y) or not finite_number(contract.source.y)
        or math.abs(contract.source.y-source_y)>0.001
        or contract.source.left~=source.left or contract.source.right~=source.right then return false end
    if edge.kind=="rope_grab" then
        if contract.target.platform~=nil or contract.target.y~=edge.grab_y then return false end
    else
        local target=platforms and platforms[edge.to]
        local target_y=target and platform_height(target,edge.destination)
        if not target or not finite_number(target_y) or not finite_number(contract.target.y)
            or math.abs(contract.target.y-target_y)>0.001 or contract.target.platform~=edge.to
            or contract.target.left~=target.left or contract.target.right~=target.right then return false end
    end
    if contract.unavailable~=nil then
        if type(contract.unavailable)~="string" or complete then return false end
        local has_geometry=contract.launch_x~=nil or contract.corridor_left~=nil
            or contract.corridor_right~=nil or contract.available_distance~=nil
        if has_geometry and (not finite_number(contract.launch_x)
            or not finite_number(contract.corridor_left) or not finite_number(contract.corridor_right)
            or not finite_number(contract.available_distance)
            or contract.corridor_left>contract.corridor_right
            or contract.launch_x<contract.corridor_left or contract.launch_x>contract.corridor_right) then return false end
        return true
    end
    if not finite_number(contract.launch_x) or not finite_number(contract.start_x)
        or not finite_number(contract.corridor_left) or not finite_number(contract.corridor_right)
        or not finite_number(contract.available_distance) or not finite_number(contract.runup_distance)
        or not finite_number(contract.min_speed) or contract.min_speed<=0
        or not finite_number(contract.window_before) or contract.window_before<0
        or not finite_number(contract.window_after) or contract.window_after<0
        or contract.corridor_left>contract.corridor_right
        or contract.launch_x<contract.corridor_left or contract.launch_x>contract.corridor_right
        or contract.start_x<contract.corridor_left or contract.start_x>contract.corridor_right
        or (contract.launch_x-contract.start_x)*sign<12 then return false end
    return true
end

local function unique_projection(match)
    local candidates = match and match.candidates
    return not candidates or not candidates[2] or math.abs(candidates[1].distance - candidates[2].distance) >= 0.001
end

function M.native_platform(graph, ctx, world, character)
    local scene = ctx.scene
    -- Foothold IDs are map-local. Only trust the ownership table built from
    -- this scene's navigation snapshot and the same-tick grounded observation.
    if graph.foothold_platform and graph.navigation and scene and scene.terrain
        and scene.terrain.navigation == graph.navigation and world.map_id ~= nil and scene.map_id == world.map_id
        and world.scene_generation ~= nil and scene.scene_generation == world.scene_generation then
        local actor = ctx.game.character
        local physics = actor and actor.physics
        local id = physics and physics.support_foothold_id
        if finite_number(id) and id > 0 and id % 1 == 0 and actor.on_ground == true and physics.on_ground == true
            and actor.on_rope ~= true and character.on_rope ~= true and actor.x == character.x and actor.y == character.y
            and physics.update_id ~= nil and physics.update_id == actor.native_updates then
            local platform = graph.foothold_platform[id]
            if platform then return platform, physics.x end
        end
    end
end

local function directional_source_platform(terrain, graph, ctx, world, character, edge)
    local x, y = character.x, character.y
    if edge.kind ~= "rope_grab" then
        local platform, native_x = M.native_platform(graph, ctx, world, character)
        if platform and platform ~= edge.from then return platform end
        if platform and finite_number(native_x) then return platform, native_x end
    end
    return terrain.platform_at(graph, x, y, 20)
end

local function prefer_later_gap_launch(mover, actor, edge, native_x, relative, native_relative, speed, interval, window_after)
    if not native_x or edge.kind ~= "horizontal_jump" or edge.provenance ~= "derived_horizontal"
        or not finite_number(edge.rise) or edge.rise <= 0 or not finite_number(speed) then return false end
    local physics, movement = actor.physics, actor.movement
    if not finite_number(physics.y) or not physics.velocity or not finite_number(physics.velocity.x)
        or not finite_number(physics.step_ms) or physics.step_ms <= 0
        or not movement or movement.model ~= "v17_normal_continuous_v1"
        or not finite_number(movement.max_jump_height) or movement.max_jump_height <= 0 then return false end

    local step = physics.step_ms / 1000
    -- At 30Hz a consumer can miss one 30ms native update. Keep both projected
    -- positions on this foothold and within the already admitted window.
    if interval <= 0 or interval > 2 * step then return false end
    local stride = speed * step
    local reserve = 2 * math.max(speed, mover.runup_model_speed) * step
    if math.max(relative, native_relative) + reserve > window_after then return false end
    local sign = mover.runup_sign
    local future_x = native_x + sign * reserve
    local source, target = mover.graph.platforms[edge.from], mover.graph.platforms[edge.to]
    if future_x < mover.runup_left or future_x > mover.runup_right then return false end
    local lip = sign > 0 and target.left or target.right
    if (lip - (sign > 0 and source.right or source.left)) * sign <= 0 then return false end
    local lip_y = platform_height(target, lip)
    if not lip_y or math.floor(physics.y - 1) <= lip_y then return false end

    -- Ordinary-flight reference, not a reachability gate. Compare to first
    -- contact at the lip; the planned destination is only a steering point.
    local gravity = 2000 -- native ordinary reference, V17 motion rules §4.3–4.5
    local apex = math.sqrt(2 * movement.max_jump_height / gravity)
    local function reaches_lip(x,y)
        local rise = math.floor(y - 1) - lip_y
        if rise <= 0 or rise > movement.max_jump_height then return false end
        local time = apex + math.sqrt(apex * apex - 2 * rise / gravity)
        return (lip - x) * sign <= speed * time
    end
    -- Native navigation can omit unsafe IDs without dropping their geometry.
    if not source.foothold_ids or #source.foothold_ids ~= #source.segments / 4
        or reaches_lip(native_x, physics.y) then return false end
    for i,id in ipairs(source.foothold_ids) do
        if id == physics.support_foothold_id then
            local a,b,y1,y2 = table.unpack(source.segments, 4*i-3, 4*i)
            if a >= b or math.min(native_x, future_x) < a or math.max(native_x, future_x) > b then return false end
            local slope = (y2-y1)/(b-a)
            for steps = 1, 2 do
                local advance = steps * stride
                if math.max(relative, native_relative) + advance <= mover.runup_window_after
                    and reaches_lip(native_x + sign * advance, physics.y + sign * advance * slope) then
                    return true
                end
            end
            break
        end
    end
    return false
end

local function directional_launch_step(mover, ctx, world, character, edge, now, player, terrain)
    if mover.phase == "directional_prepare" then
        if character.on_ground ~= true then
            if not player.move(nil) then return nil, "unsupported_edge" end
            return nil
        end
        local actual, native_x = directional_source_platform(terrain, mover.graph, ctx, world, character, edge)
        local source = mover.graph.platforms and mover.graph.platforms[edge.from]
        if actual ~= edge.from or not source then
            mover.runup_failure_detail = "source_mismatch"
            return nil, "runup_unavailable"
        end
        local contract = edge.directional_launch
        mover.runup_contract_source=type(contract)=="table" and "planner" or "missing"
        if not directional_contract_valid(mover,edge,contract,false) then
            if type(contract)=="table" then mover.runup_contract_source="invalid" end
            mover.runup_failure_detail="launch_contract_invalid"
            return nil,"runup_unavailable"
        end
        mover.runup_available_distance=contract.available_distance
        mover.runup_model_speed,mover.runup_model_jump_height=contract.model_speed,contract.model_jump_height
        mover.runup_sign,mover.runup_direction=contract.sign,contract.direction
        mover.runup_target,mover.runup_launch_x=contract.start_x,contract.launch_x
        mover.runup_left,mover.runup_right=contract.corridor_left,contract.corridor_right
        mover.runup_min_speed,mover.runup_lead,mover.runup_wall_x=contract.min_speed,contract.lead,contract.wall_x
        mover.runup_window_before,mover.runup_window_after=contract.window_before or 8,contract.window_after or 4
        if contract.unavailable then
            mover.runup_failure_detail=contract.unavailable
            return nil,"runup_unavailable"
        end
        if native_x and (native_x < contract.corridor_left or native_x > contract.corridor_right
            or character.x < contract.corridor_left or character.x > contract.corridor_right) then
            mover.runup_failure_detail = "runup_outside_source"
            return nil, "runup_unavailable"
        end
        mover.runup_timeout=2+2*math.abs(character.x-contract.start_x)/contract.model_speed
        mover.runup_duration=2+2*math.abs(contract.launch_x-contract.start_x)/contract.model_speed
        mover.phase, mover.phase_time = "directional_approach", now
        return nil
    end

    local in_corridor = character.x >= mover.runup_left and character.x <= mover.runup_right
    if mover.phase == "directional_approach" and character.on_ground == false
        and in_corridor and now - mover.phase_time < mover.runup_timeout then
        local projected, match = terrain.platform_at(mover.graph, character.x, character.y, 20, true)
        if projected == edge.from and unique_projection(match) then
            -- 等落回助跑平台；不能把这次腾空当作之后的正式起跳。
            if not player.move(nil) then return nil, "unsupported_edge" end
            return nil
        end
    end
    local actual, native_x
    if character.on_ground == true then
        actual, native_x = directional_source_platform(terrain, mover.graph, ctx, world, character, edge)
        in_corridor = in_corridor and (not native_x or native_x >= mover.runup_left and native_x <= mover.runup_right)
    end
    if character.on_ground ~= true or actual ~= edge.from or not in_corridor then
        mover.runup_failure_detail = character.on_ground ~= true and "runup_airborne"
            or actual ~= edge.from and "source_mismatch" or "runup_outside_source"
        return nil, "runup_unavailable"
    end
    if mover.runup_native_settle and not native_x then
        mover.runup_failure_detail = "source_mismatch"
        return nil, "runup_unavailable"
    end
    if mover.phase == "directional_approach" then
        if now-mover.phase_time >= mover.runup_timeout then
            mover.runup_failure_detail = "approach_timeout"
            return nil, "runup_unavailable"
        else
            local physics = ctx.game.character and ctx.game.character.physics
            local velocity = physics and physics.velocity and physics.velocity.x
            -- At 125 speed the trace stopped only 0.02/1.14px from the lip; 14px covers
            -- one 3.75px frame plus 9.825px neutral braking while retaining 30px of runway.
            local early_window = 14
            local edge_start = mover.runup_sign > 0 and mover.runup_left + 8 or mover.runup_right - 8
            local planned_distance = math.abs(mover.runup_launch_x - mover.runup_target)
            local offset = (character.x - mover.runup_target) * mover.runup_sign
            local native_offset = native_x and (native_x - mover.runup_target) * mover.runup_sign
            -- Shallow gap jumps can need the same reversal; do not opt deep
            -- falls (also represented as horizontal_jump) into this brake.
            local drop_max = mover.graph.model and mover.graph.model.drop_max
            local derived_horizontal = edge.kind == "horizontal_jump" and edge.provenance == "derived_horizontal"
            local shallow_horizontal = derived_horizontal and finite_number(edge.rise)
                and finite_number(drop_max) and edge.rise <= 0 and -edge.rise <= drop_max
            local native_horizontal = derived_horizontal and finite_number(edge.rise)
                and (edge.rise >= 0 or finite_number(drop_max) and -edge.rise <= drop_max)
            local raised_jump = edge.kind == "jumpup" and finite_number(edge.rise) and edge.rise >= 40
            local common_candidate = mover.runup_right - mover.runup_left <= 90.001
                and math.abs(mover.runup_target - edge_start) <= 0.001
                and planned_distance - early_window >= 30
                and finite_number(mover.runup_model_speed) and mover.runup_model_speed <= 125
                and finite_number(velocity) and velocity * mover.runup_sign < -1
                and offset > 4 and offset <= early_window
            local early_candidate = (raised_jump or shallow_horizontal) and common_candidate
                and math.abs(velocity) <= mover.runup_model_speed + 0.001
            local native_candidate = (edge.kind == "jumpup" or native_horizontal) and common_candidate
                and native_offset and native_offset > 4 and native_offset <= early_window
                and directional_contract_valid(mover,edge,edge.directional_launch,true)
            local flat_brake_segment, connected_brake_segment = false, false
            if early_candidate or native_candidate then
                local source = mover.graph.platforms and mover.graph.platforms[edge.from]
                local contract_y = edge.directional_launch.source.y
                local brake_left = mover.runup_sign > 0 and mover.runup_left
                    or mover.runup_target - early_window
                local brake_right = mover.runup_sign > 0 and mover.runup_target + early_window
                    or mover.runup_right
                local covered = brake_left
                local open_outer_lip = source and (mover.runup_sign > 0
                    and mover.runup_left == source.left and source.open_left
                    or mover.runup_sign < 0 and mover.runup_right == source.right and source.open_right)
                flat_brake_segment = not shallow_horizontal or open_outer_lip == true
                connected_brake_segment = open_outer_lip == true
                for index=1,#(source and source.segments or {}),4 do
                    local left,right,y1,y2=source.segments[index],source.segments[index+1],
                        source.segments[index+2],source.segments[index+3]
                    if right>brake_left and left<brake_right then
                        if left>covered+0.001 then
                            flat_brake_segment,connected_brake_segment=false,false
                            break
                        end
                        if math.abs(y1-contract_y)>0.001 or math.abs(y2-contract_y)>0.001 then
                            flat_brake_segment=false
                        end
                        covered=math.max(covered,math.min(right,brake_right))
                    end
                end
                flat_brake_segment=flat_brake_segment and covered>=brake_right-0.001
                connected_brake_segment=connected_brake_segment and covered>=brake_right-0.001
            end
            local legacy_settle = early_candidate and flat_brake_segment
            local native_settle = native_candidate and connected_brake_segment
                and (not flat_brake_segment or math.abs(velocity) <= mover.runup_model_speed + 0.001)
            local early_settle = legacy_settle or native_settle
            if math.abs(character.x-mover.runup_target) <= 4 or early_settle then
                if not player.move(nil) then return nil, "unsupported_edge" end
                mover.phase, mover.phase_time = "directional_settle", now
                mover.runup_x, mover.runup_time = character.x, now
                mover.runup_native_settle = native_settle and not legacy_settle or nil
            elseif not player.move(character.x < mover.runup_target and "right" or "left") then
                return nil, "unsupported_edge"
            end
        end
        return nil
    end
    if mover.phase == "directional_settle" then
        local physics = ctx.game.character and ctx.game.character.physics
        local velocity = physics and physics.velocity and physics.velocity.x
        local stable = finite_number(velocity) and math.abs(velocity) < 1
            or not mover.runup_native_settle and type(velocity) ~= "number"
                and now > mover.runup_time and character.x == mover.runup_x
        if now-mover.phase_time >= 0.5 then
            mover.runup_failure_detail = "settle_timeout"
            return nil, "runup_unavailable"
        elseif not player.move(nil) then
            return nil, "unsupported_edge"
        elseif stable then
            if mover.runup_native_settle then
                local display_runway=(mover.runup_launch_x-character.x)*mover.runup_sign
                local native_runway=(mover.runup_launch_x-native_x)*mover.runup_sign
                if math.min(display_runway,native_runway)<30 then
                    mover.runup_failure_detail="runup_too_short"
                    return nil,"runup_unavailable"
                end
            end
            mover.phase, mover.phase_time, mover.runup_native_settle = "directional_runup", now, nil
            mover.runup_x, mover.runup_time = character.x, now
        else
            mover.runup_x, mover.runup_time = character.x, now
        end
        return nil
    end
    if mover.phase == "directional_runup" then
        if not directional_contract_valid(mover,edge,edge.directional_launch,true) then
            mover.runup_contract_source="invalid"
            mover.runup_failure_detail="launch_contract_invalid"
            return nil,"runup_unavailable"
        end
        local dt = now-mover.runup_time
        local speed = dt > 0 and (character.x-mover.runup_x)*mover.runup_sign/dt or 0
        local physics = ctx.game.character and ctx.game.character.physics
        local velocity = physics and physics.velocity and physics.velocity.x
        if type(velocity) == "number" then speed=velocity*mover.runup_sign end
        mover.runup_observed_speed=speed
        local relative=(character.x-mover.runup_launch_x)*mover.runup_sign
        local native_relative=native_x and (native_x-mover.runup_launch_x)*mover.runup_sign or relative
        local tick_delta=ctx.tick and ctx.tick.delta
        local interval=math.max(dt,type(tick_delta)=="number" and tick_delta>0 and tick_delta or 0)
        local sampled_step=math.abs(character.x-mover.runup_x)
        local modeled_step=edge.directional_launch.model_speed*interval*1.5
        local window_after=mover.runup_window_after
        if speed>=mover.runup_min_speed then
            window_after=window_after+math.min(sampled_step,modeled_step)
        end
        mover.runup_window_after_effective=window_after
        if now-mover.phase_time >= mover.runup_duration or math.max(relative,native_relative) > window_after then
            mover.runup_failure_detail = now-mover.phase_time >= mover.runup_duration
                and "runup_timeout" or "launch_overshoot"
            return nil, "runup_unavailable"
        elseif not player.move(mover.runup_direction) then
            return nil, "unsupported_edge"
        elseif math.min(relative,native_relative) >= -mover.runup_window_before and speed >= mover.runup_min_speed
            and not prefer_later_gap_launch(mover, ctx.game.character, edge, native_x, relative, native_relative,
                speed, interval, window_after) then
            if not player.jump() then return nil, "unsupported_edge" end
            record_launch(mover,ctx,character,speed)
            mover.runup_launch_speed,mover.runup_launch_at=speed,character.x
            return "launched"
        end
        mover.runup_x,mover.runup_time=character.x,now
    end
    return nil
end

function M.set_path(mover, edges)
    if type(edges) ~= "table" then return false, "invalid_edge" end
    mover.edges, mover.index, mover.status = edges, 1, "running"
    mover.started, mover.retries, mover.reason, mover.downjump_preheld, mover.last_failure = nil, 0, nil, nil, nil
    reset_edge_diagnostics(mover)
    mover.diagnostic_edges, mover.diagnostic_index = nil, nil
    mover.on_rope,mover.rope_index,mover.rope_node=nil,nil,nil
    mover.portal_phase, mover.portal_generation, mover.portal_started = nil, nil, nil
    return true
end

local function stop(mover, preserve_action)
    game.player.move(nil)
    if not preserve_action or mover.jump_held then game.player.jump(false) end
    mover.stop_pending = mover.stop_pending or mover.jump_held or nil
    mover.status, mover.started, mover.jump_held, mover.downjump_preheld = "done", nil, nil, nil
    mover.on_rope,mover.rope_index,mover.rope_node=nil,nil,nil
    mover.portal_phase, mover.portal_generation, mover.portal_started = nil, nil, nil
end

function M.stop(mover)
    stop(mover, false)
end

function M.stop_preserving_action(mover)
    stop(mover, true)
end

-- 绳梯攀爬每 30ms 直接把 y 写 3px，GUI 下 physics.velocity 可能是 0 或未知，不能用于判定附着。
-- 跳跃弧线每步 y 变化随重力连续改变，2..4px 的窗口最多连续出现一次（连续两次以上即可排除普通跳跃）；
-- 因此把连续三次同向约 3px 的采样视为已进入攀爬步进。
local function climb_step(mover, character, axis_x, rope, tick_delta)
    local function reset()
        mover.rope_step_streak, mover.rope_last_y = 0, character.y
        return false
    end
    if character.on_ground == true or math.abs(character.x - axis_x) > 10 then return reset() end
    if type(rope) == "table" and type(rope.y1) == "number" and type(rope.y2) == "number" then
        local top, bottom = math.min(rope.y1, rope.y2), math.max(rope.y1, rope.y2)
        if character.y < top - 20 or character.y > bottom + 20 then return reset() end
    end
    local previous = mover.rope_last_y
    mover.rope_last_y = character.y
    if type(previous) ~= "number" then
        mover.rope_step_streak = 0
        return false
    end
    local dy = character.y - previous
    -- 同一原生更新的重复样本不算新的一步，也不打断连续计数。
    if dy == 0 then return false end
    local rise = -dy
    -- 攀爬每个 tick 的位移由 tick 间隔决定（100px/s；30ms tick 约 3px，100ms tick 约 10px），
    -- 不能按固定 3px 窗口判定。跳跃弧线受重力影响每 tick 位移连续变化，不会连续 3 次落在同一窗口。
    local delta = type(tick_delta) == "number" and tick_delta > 0 and tick_delta or 0.03
    local expected = 100 * delta
    if rise >= expected * 0.55 and rise <= expected * 1.5 then
        mover.rope_step_streak = mover.rope_step_streak + 1
        return mover.rope_step_streak >= 3
    end
    mover.rope_step_streak = 0
    return false
end

local function static_rope_attachment(mover,ctx,character,edge,now,rope_index,axis_x,prefix)
    prefix=prefix or "rope_static"
    local node_key,x_key,y_key,streak_key,since_key=prefix.."_node",prefix.."_x",
        prefix.."_y",prefix.."_streak",prefix.."_since"
    local physics=ctx.game.character and ctx.game.character.physics
    local velocity=physics and physics.velocity
    local velocity_unknown=not velocity
        or type(velocity.x)~="number" and type(velocity.y)~="number"
    local node
    rope_index,axis_x=rope_index or edge.rope_index,axis_x or edge.destination
    if character.on_ground==false and math.abs(character.x-axis_x)<=10 and velocity_unknown then
        for _,candidate in ipairs(mover.graph.rope_nodes or {}) do
            if candidate.rope==rope_index and math.abs(candidate.y-character.y)<=1 then
                node=candidate
                break
            end
        end
    end
    if not node then
        mover[node_key],mover[x_key],mover[y_key],mover[streak_key],mover[since_key]=nil,nil,nil,0,nil
        return nil
    end
    if mover[node_key]==node.node and mover[y_key]==character.y
        and math.abs((mover[x_key] or character.x)-character.x)<=1 then
        mover[streak_key]=(mover[streak_key] or 0)+1
    else
        mover[node_key],mover[x_key],mover[y_key],mover[streak_key],mover[since_key]=
            node.node,character.x,character.y,1,now
    end
    if mover[streak_key]>=3 and now-(mover[since_key] or now)>=0.15 then return node end
    return nil
end

local function rope_at(graph, rope_index)
    local ropes = type(graph) == "table" and graph.ropes
    if type(ropes) ~= "table" or type(rope_index) ~= "number" then return nil end
    for _, rope in ipairs(ropes) do
        if type(rope) == "table" and rope.index == rope_index then return rope end
    end
end

local function step(mover, ctx, world)
    if mover.stop_pending and mover.status == "running" then
        mover.stop_pending, mover.release_tick = nil, ctx.tick.index
        return "running"
    end
    if mover.jump_held and (mover.status ~= "running" or not mover.started or mover.active_edges ~= mover.edges or mover.active_index ~= mover.index) then
        game.player.move(nil)
        game.player.jump(false)
        mover.jump_held = nil
        if mover.status == "running" then
            mover.release_tick = ctx.tick.index
            return "running"
        end
    end
    if mover.release_tick ~= nil then
        if ctx.tick.index == mover.release_tick then return mover.status, mover.reason end
        mover.release_tick = nil
    end
    if mover.status ~= "running" then return mover.status, mover.reason end
    if mover.diagnostic_edges ~= mover.edges or mover.diagnostic_index ~= mover.index then
        mover.diagnostic_edges, mover.diagnostic_index = mover.edges, mover.index
        reset_edge_diagnostics(mover)
    end
    local edge = mover.edges[mover.index]
    if not edge then
        M.stop(mover)
        return "done"
    end
    local reason
    if type(edge) ~= "table" or type(edge.kind) ~= "string" then
        reason = "invalid_edge"
    elseif edge.kind ~= "walk" and edge.kind ~= "step" and edge.kind ~= "jumpup" and edge.kind ~= "horizontal_jump" and edge.kind ~= "downjump" and edge.kind ~= "drop" and edge.kind ~= "rope"
        and edge.kind ~= "rope_grab" and edge.kind ~= "rope_climb" and edge.kind ~= "rope_leave" and edge.kind ~= "rope_hop"
        and edge.kind ~= "portal" then
        reason = "unsupported_edge"
    elseif (edge.kind ~= "rope_climb" and type(edge.destination) ~= "number") or (edge.kind == "step" and type(edge.to) ~= "number")
        or (edge.kind == "portal" and (type(edge.from) ~= "number" or type(edge.to) ~= "number"
            or type(edge.x) ~= "number" or type(edge.y) ~= "number" or type(edge.target_y) ~= "number"
            or type(edge.map_id) ~= "number" or type(edge.shortcut_id) ~= "string" or edge.activation ~= "up")) then
        reason = "invalid_edge"
    end
    local character = world and world.character
    if not reason and (not character or type(character.x) ~= "number" or type(character.y) ~= "number" or ((edge.kind == "jumpup" or edge.kind == "horizontal_jump" or edge.kind == "downjump" or edge.kind == "drop" or edge.kind == "rope" or edge.kind == "rope_grab" or edge.kind == "rope_climb" or edge.kind == "rope_leave" or edge.kind == "rope_hop" or edge.kind == "portal") and type(character.on_ground) ~= "boolean")) then
        reason = "character_unavailable"
    end
    if reason then
        game.player.move(nil)
        if mover.jump_held then game.player.jump(false); mover.jump_held = nil; mover.release_tick = ctx.tick.index end
        mover.status, mover.reason = "failed", reason
        return "failed", reason
    end
    local now = (ctx.tick and ctx.tick.time) or world.now
    if (edge.kind == "horizontal_jump" or edge.kind == "jumpup") and mover.started
        and mover.launch_source == "jump_command"
        and (mover.phase == "flight" or mover.phase == "launch" or mover.phase == "wait") then
        -- The launch tick supplies the baseline, not evidence. Sample through the
        -- landing tick and remember a decrease even if HP recovers before contact.
        local before, after = mover.jump_previous_hp, character.hp
        if not mover.jump_hp_loss and before and after and after < before then
            mover.jump_hp_loss = {kind = "hp_decrease", hp_before = before, hp_after = after}
        end
        mover.jump_previous_hp = after
    end
    if edge.kind == "portal" then
        local p, terrain = ctx.game.player, require("lib.terrain")
        local function fail(failure)
            p.move(nil)
            mover.status, mover.reason = "failed", failure
            return mover.status, mover.reason
        end
        if world.ready ~= true or world.map_id ~= edge.map_id or type(world.scene_generation) ~= "number" then
            return fail("scene_changed")
        end
        if mover.active_edges ~= mover.edges or mover.active_index ~= mover.index then
            mover.active_edges, mover.active_index, mover.edge_started = mover.edges, mover.index, now
            mover.portal_phase, mover.portal_generation, mover.portal_started = "align", world.scene_generation, nil
            mover.progress_time, mover.progress_x = now, character.x
            mover.edge_timeout = 10
            local movement = ctx.game.character and ctx.game.character.movement
            local speed = movement and movement.max_speed
            if finite_number(speed) and speed > 0 then
                mover.edge_timeout = math.min(120, 10 + 2 * math.abs(edge.x - character.x) / speed)
            end
        end
        if world.scene_generation ~= mover.portal_generation then return fail("scene_changed") end
        local platform = character.on_ground == true
            and terrain.platform_at(mover.graph, character.x, character.y, 20) or nil
        if mover.portal_phase == "align" then
            if character.on_ground ~= true or platform ~= edge.from then return fail("landing_mismatch") end
            if math.abs(character.x - edge.x) <= 12 then
                p.move(nil)
                mover.portal_phase, mover.portal_started = "settle", now
                return "running"
            end
            if now - mover.edge_started >= mover.edge_timeout then return fail("timeout") end
            if now - mover.progress_time >= 2 then
                if math.abs(character.x - mover.progress_x) < 5 then return fail("no_progress") end
                mover.progress_time, mover.progress_x = now, character.x
            end
            if not p.move(character.x < edge.x and "right" or "left") then return fail("unsupported_edge") end
            return "running"
        end
        if mover.portal_phase == "settle" then
            p.move(nil)
            if character.on_ground ~= true or platform ~= edge.from then return fail("landing_mismatch") end
            if math.abs(character.x - edge.x) > 16 then
                mover.portal_phase, mover.portal_started = "align", nil
                mover.progress_time, mover.progress_x = now, character.x
                return "running"
            end
            if now - mover.portal_started < 0.15 then return "running" end
            if not M.await_vertical(ctx) then return "running" end
            if not p.move("up", "protected") then return fail("unsupported_edge") end
            mover.portal_phase, mover.portal_started = "release", now
            return "running"
        end
        if mover.portal_phase == "release" then
            p.move(nil)
            mover.portal_phase = "waiting"
            return "running"
        end
        p.move(nil)
        local dx, dy = character.x - edge.destination, character.y - edge.target_y
        local radius = type(edge.landing_radius) == "number" and edge.landing_radius or 40
        if character.on_ground == true and platform == edge.to and dx * dx + dy * dy <= radius * radius then
            mover.index, mover.started, mover.retries = mover.index + 1, nil, 0
            mover.portal_phase, mover.portal_generation, mover.portal_started = nil, nil, nil
            if mover.index > #mover.edges then mover.status = "done"; return "done" end
            return "running"
        end
        local timeout = type(edge.timeout) == "number" and edge.timeout or 3
        if now - mover.portal_started >= timeout then
            return fail(character.on_ground == true and platform and platform ~= edge.from
                and "portal_landing_mismatch" or "portal_timeout")
        end
        return "running"
    end
    if edge.kind == "horizontal_jump" then
        local p, terrain = ctx.game.player, require("lib.terrain")
        if type(edge.from) ~= "number" or type(edge.to) ~= "number" or type(edge.x) ~= "number" then
            p.move(nil)
            mover.status, mover.reason = "failed", "invalid_edge"
            return "failed", mover.reason
        end
        if mover.active_edges ~= mover.edges or mover.active_index ~= mover.index then
            mover.active_edges, mover.active_index, mover.edge_started = mover.edges, mover.index, now
            mover.airborne = nil
        end
        if not mover.started then
            mover.started, mover.phase, mover.start_y = now, "directional_prepare", character.y
            mover.progress_time, mover.progress_x = now, character.x
        end
        local failure
        if now - mover.edge_started >= 10 then failure = "timeout" end
        if not failure and directional_phase(mover.phase) then
            local launched
            launched,failure=directional_launch_step(mover,ctx,world,character,edge,now,p,terrain)
            if launched then
                mover.phase,mover.phase_time,mover.airborne,mover.jump_held="flight",now,false,true
            end
        elseif not failure and mover.phase == "flight" then
            if character.on_ground == false then mover.airborne = true end
            if mover.airborne and character.on_ground == true then
                p.move(nil)
                if mover.jump_held then p.jump(false); mover.jump_held = nil end
                local platform = terrain.platform_at(mover.graph, character.x, character.y, 20)
                -- destination is a steering point, not a landing strip: a
                -- grounded actor on the planned platform has crossed the gap.
                if platform ~= edge.to then
                    failure = "landing_mismatch"
                else
                    mover.phase = "complete"
                end
            else
                local direction = character.x < edge.destination and "right" or "left"
                if (direction == "right" and character.x >= edge.destination - 8)
                    or (direction == "left" and character.x <= edge.destination + 8) then
                    if not p.move(nil) then failure = "unsupported_edge" end
                elseif not p.move(direction) then
                    failure = "unsupported_edge"
                end
                if mover.jump_held and now - mover.phase_time >= 0.3 then
                    p.jump(false)
                    mover.jump_held = nil
                end
                if not failure and now - mover.progress_time >= 2 then
                    if math.abs(character.x - mover.progress_x) < 5 then failure = "no_progress" end
                    mover.progress_time, mover.progress_x = now, character.x
                end
            end
        end
        if failure then
            p.move(nil)
            if mover.jump_held then p.jump(false); mover.jump_held = nil end
            if failure ~= "timeout" and failure ~= "landing_mismatch"
                and failure ~= "runup_unavailable" and mover.retries < 1 then
                mover.retries, mover.started, mover.airborne = mover.retries + 1, nil, nil
                reset_edge_diagnostics(mover)
                return "running"
            end
            mover.status, mover.reason = "failed", failure
            return "failed", failure
        end
        if mover.phase == "complete" then
            p.move(nil)
            mover.index, mover.started, mover.retries, mover.airborne = mover.index + 1, nil, 0, nil
            if mover.index > #mover.edges then mover.status = "done"; return "done" end
        end
        return "running"
    end
    if edge.kind == "rope_grab" or edge.kind == "rope_climb" or edge.kind == "rope_leave" or edge.kind == "rope_hop" then
        local p = ctx.game.player
        local terrain = require("lib.terrain")
        local invalid
        if edge.kind == "rope_climb" then
            if type(edge.x) ~= "number" or type(edge.target_y) ~= "number" then invalid = true end
        elseif edge.kind == "rope_leave" then
            if type(edge.x) ~= "number" or type(edge.destination) ~= "number" or type(edge.to) ~= "number" then
                invalid = true
            end
        elseif edge.kind == "rope_hop" then
            -- rope_hop 只用目标绳轴决定跳跃方向；x 是源绳轴，执行时由当前绳上位置代替。
            if type(edge.destination) ~= "number" then invalid = true end
        elseif type(edge.x) ~= "number" or type(edge.destination) ~= "number" then
            invalid = true
        end
        if invalid then
            p.move(nil)
            if mover.jump_held then p.jump(false); mover.jump_held = nil; mover.release_tick = ctx.tick.index end
            mover.status, mover.reason = "failed", "invalid_edge"
            return "failed", mover.reason
        end
        -- 绳上状态无法靠重复同一相位恢复，缺失或绳索不匹配时直接失败，不做重试。
        -- rope_hop 的 rope_index 是目标绳，源绳记录在 from_rope_index。
        local source_rope = edge.kind == "rope_hop" and edge.from_rope_index or edge.rope_index
        if edge.kind ~= "rope_grab" and (mover.on_rope ~= true
            or (type(source_rope) == "number" and type(mover.rope_index) == "number"
                and source_rope ~= mover.rope_index)) then
            p.move(nil)
            mover.on_rope,mover.rope_index,mover.rope_node=nil,nil,nil
            mover.status, mover.reason = "failed", "rope_mismatch"
            return "failed", mover.reason
        end
        if mover.active_edges ~= mover.edges or mover.active_index ~= mover.index then
            mover.active_edges,mover.active_index,mover.edge_started=mover.edges,mover.index,now
            mover.airborne,mover.downjump_preheld,mover.rope_top_exit_platform=nil,nil,nil
            local movement = ctx.game.character and ctx.game.character.movement
            local speed = movement and movement.max_speed
            if type(speed) ~= "number" or speed <= 0 or speed ~= speed or speed == math.huge then speed = 100 end
            if edge.kind == "rope_grab" then
                mover.edge_timeout = 10 + 2 * math.abs(edge.x - character.x) / speed
            elseif edge.kind == "rope_climb" then
                mover.edge_timeout = 10 + 2 * math.abs(edge.target_y - character.y) / 100
            else
                mover.edge_timeout = 10
            end
        end
        if not mover.started then
            if mover.retries == 0 then mover.edge_started, mover.airborne = now, nil end
            mover.started, mover.phase_time = now, now
            mover.rope_last_y,mover.rope_step_streak=nil,0
            mover.rope_static_node,mover.rope_static_x,mover.rope_static_y,
                mover.rope_static_streak,mover.rope_static_since=nil,nil,nil,0,nil
            mover.hop_source_static_node,mover.hop_source_static_x,mover.hop_source_static_y,
                mover.hop_source_static_streak,mover.hop_source_static_since=nil,nil,nil,0,nil
            if edge.kind=="rope_hop" and mover.retries==0 then
                mover.hop_source_recoveries,mover.hop_clear_source=0,nil
            end
            mover.leave_preheld,mover.rope_align_wait,mover.rope_align_x,mover.rope_align_time=nil,nil,nil,nil
            mover.ground_up_started = nil
            if edge.kind == "rope_grab" then
                local source = mover.graph.platforms and mover.graph.platforms[edge.from]
                if source and character.on_ground then
                    local actual, match = terrain.platform_at(mover.graph, character.x, character.y, 20, true)
                    if not unique_projection(match) then actual = nil end
                    local launch_supported = false
                    for i = 1, #(source.segments or {}), 4 do
                        if edge.x >= source.segments[i] and edge.x <= source.segments[i+1] then
                            launch_supported = true; break
                        end
                    end
                    if actual ~= edge.from or not launch_supported then
                        p.move(nil); p.jump(false)
                        mover.rope_retry_platform = actual
                        mover.status, mover.reason = "failed", "rope_source_mismatch"
                        return "failed", mover.reason
                    end
                end
                mover.rope_grab_start_phase,mover.runup_target,mover.runup_observed_speed,
                    mover.rope_grab_steer,mover.rope_drop_preheld=nil,nil,nil,nil,nil
                mover.rope_drop_map,mover.rope_drop_generation,mover.rope_preattached=nil,nil,nil
                local rope = rope_at(mover.graph, edge.rope_index)
                local top, bottom
                if type(rope) == "table" and type(rope.y1) == "number" and type(rope.y2) == "number" then
                    top, bottom = math.min(rope.y1, rope.y2), math.max(rope.y1, rope.y2)
                end
                local grab_y = type(edge.grab_y) == "number" and edge.grab_y or edge.destination
                local source = mover.graph.platforms and mover.graph.platforms[edge.from]
                local axis_supported = false
                if source and type(source.segments) == "table" then
                    for i = 1, #source.segments, 4 do
                        if edge.destination >= source.segments[i] and edge.destination <= source.segments[i+1] then
                            axis_supported = true; break
                        end
                    end
                end
                if top and bottom and bottom >= character.y - 20 and top <= character.y and axis_supported then
                    -- 地面按上仅适用于绳轴位于源平台的情况；轴在外侧必须跳抓。
                    mover.phase = "ground"
                elseif grab_y-character.y>10 then
                    if axis_supported then
                        -- 绳轴在平台投影内且绳顶位于脚下：对准后下跳穿过单向平台抓绳。
                        mover.phase="align"
                        mover.rope_drop_preheld=false
                    else
                        -- 绳轴在平台外：走出平台后下落抓取。
                        mover.phase="walkoff"
                    end
                elseif math.abs(edge.destination - edge.x) > 6 then
                    mover.phase = "directional_prepare"
                else
                    mover.phase = "align"
                end
                mover.rope_grab_start_phase = mover.phase
            elseif edge.kind == "rope_climb" then
                mover.phase = "climb"
                mover.progress_time, mover.progress_y = now, character.y
                local rope = rope_at(mover.graph, edge.rope_index)
                if type(rope) == "table" and type(rope.y1) == "number" and type(rope.y2) == "number" then
                    local top = math.min(rope.y1, rope.y2)
                    -- 靠近绳顶时继续按上，让原版顶端退出把角色放到上层平台。
                    mover.climb_top_exit = not edge.rope_portal and edge.target_y < character.y
                        and math.abs(edge.target_y - top) <= 10
                else
                    mover.climb_top_exit = nil
                end
            elseif edge.kind == "rope_hop" then
                p.move(nil, "y")
                mover.phase = "hop"
                mover.leave_direction = edge.destination >= character.x and "right" or "left"
            else
                p.move(nil, "y")
                mover.phase = "leave"
                mover.leave_direction = edge.destination >= character.x and "right" or "left"
                mover.progress_time, mover.progress_x = now, character.x
                -- Only the rope top can exit by climbing up. A same-axis
                -- intermediate platform requires a sideways rope jump.
                local rope = rope_at(mover.graph, edge.rope_index)
                local top = rope and math.min(rope.y1, rope.y2)
                local target = mover.graph.platforms and mover.graph.platforms[edge.to]
                local node_y = character.y
                for _, node in ipairs(mover.graph.rope_nodes or {}) do
                    if node.node == edge.from then node_y = node.y; break end
                end
                mover.leave_top_exit = math.abs(edge.destination - edge.x) <= 8
                    and top and math.abs(node_y - top) <= 20
                mover.leave_target_x = edge.destination
                mover.leave_no_space, mover.leave_same_axis = nil, nil
                if math.abs(edge.destination - edge.x) <= 8 and not mover.leave_top_exit and target then
                    mover.leave_same_axis = true
                    if edge.x + 16 <= target.right - 8 then mover.leave_target_x = edge.x + 16
                    elseif edge.x - 16 >= target.left + 8 then mover.leave_target_x = edge.x - 16
                    else mover.leave_no_space = true end
                    mover.leave_direction = mover.leave_target_x >= character.x and "right" or "left"
                elseif math.abs(edge.destination - edge.x) <= 8 and not mover.leave_top_exit then
                    mover.leave_no_space = true
                end
            end
        end
        local failure
        local preattach_start=edge.kind=="rope_grab" and mover.phase=="align"
            and mover.rope_drop_preheld==true
        local preattach_active=mover.rope_preattached and mover.phase=="climb"
        if preattach_start or preattach_active then
            local attached_rope,ambiguous
            if character.on_ground==false and character.on_rope==true and world.ready==true
                and world.map_id==mover.rope_drop_map
                and world.scene_generation==mover.rope_drop_generation then
                for _,rope in ipairs(mover.graph.ropes or {}) do
                    local top,bottom=math.min(rope.y1,rope.y2),math.max(rope.y1,rope.y2)
                    if math.abs(character.x-rope.x)<=10 and character.y>=top and character.y<=bottom then
                        if attached_rope then ambiguous=true else attached_rope=rope end
                    end
                end
            end
            local unique_target=attached_rope and not ambiguous and attached_rope.index==edge.rope_index
            if preattach_active then
                if not unique_target then failure="rope_mismatch" end
            elseif unique_target and type(edge.grab_y)=="number" then
                local rope_portal_path=edge.rope_portal==true
                if not rope_portal_path then
                    for index=mover.index+1,#mover.edges do
                        local candidate=mover.edges[index]
                        if candidate.kind~="rope_climb" or candidate.rope_index~=edge.rope_index then break end
                        if candidate.rope_portal then rope_portal_path=true;break end
                    end
                end
                local target_node
                if not rope_portal_path then
                    for _,node in ipairs(mover.graph.rope_nodes or {}) do
                        if node.node==edge.to and node.rope==edge.rope_index then target_node=node;break end
                    end
                end
                local top=math.min(attached_rope.y1,attached_rope.y2)
                local bottom=math.max(attached_rope.y1,attached_rope.y2)
                if target_node and target_node.y==edge.grab_y
                    and edge.grab_y>=top and edge.grab_y<=bottom then
                    mover.on_rope,mover.rope_index,mover.rope_node=true,edge.rope_index,nil
                    mover.rope_preattached=true
                    mover.climb_top_exit=nil
                    mover.phase,mover.phase_time="climb",now
                    mover.progress_time,mover.progress_y=now,character.y
                    mover.rope_last_y,mover.rope_step_streak=character.y,0
                end
            end
        end
        local attached_candidate = mover.phase == "ground" and mover.ground_up_started
            and character.on_ground == false and math.abs(character.x - edge.destination) <= 8
        if edge.kind == "rope_grab" and not attached_candidate
            and (mover.phase == "ground" or mover.phase == "align" or directional_phase(mover.phase))
            and mover.graph.platforms and mover.graph.platforms[edge.from] then
            local actual, match = terrain.platform_at(mover.graph, character.x, character.y, 20, true)
            if not unique_projection(match) then actual = nil end
            local transient_supported = (mover.phase == "ground" or mover.phase == "align"
                or mover.phase == "directional_approach") and character.on_ground == false and actual == edge.from
            if not transient_supported and (character.on_ground ~= true or actual ~= edge.from) then
                mover.rope_retry_platform, failure = character.on_ground == true and actual or nil, "rope_source_mismatch"
            end
        end
        if not failure and now - mover.edge_started >= mover.edge_timeout then
            if edge.kind == "rope_leave" then
                failure = "landing_mismatch"
            elseif edge.kind == "rope_grab" or edge.kind == "rope_hop" then
                failure = "rope_grab_failed"
            else
                failure = "timeout"
            end
        end
        if not failure and mover.phase == "ground" then
            if character.on_ground == false then
                if attached_candidate then
                    if not M.await_vertical(ctx) then return "running" end
                    if mover.launch_x == nil then record_launch(mover, ctx, character, nil, "airborne_observation") end
                    mover.phase, mover.phase_time, mover.airborne = "grab", now, true
                    if not (p.move(nil, "x") and p.move("up", "protected")) then failure = "unsupported_edge" end
                else
                    -- 被击飞时若仍在源平台上方，先松开方向，等真实接地后再继续靠近。
                    mover.ground_up_started = nil
                    if not p.move(nil) then failure = "unsupported_edge" end
                end
            else
                local physics = ctx.game.character and ctx.game.character.physics
                local vx = physics and physics.velocity and physics.velocity.x
                local delta = edge.destination - character.x
                local braking = type(vx) == "number" and delta * vx > 0 and math.abs(delta) <= vx * vx / 1600 + 8
                if braking or (math.abs(delta) <= 8 and type(vx) == "number" and math.abs(vx) > 1) then
                    if not p.move(nil) then failure = "unsupported_edge" end
                elseif math.abs(delta) > 8 then
                    if mover.ground_up_started then
                        if not p.move(nil, "y") then failure = "unsupported_edge" end
                        mover.ground_up_started = nil
                    end
                    if not failure and not p.move(delta > 0 and "right" or "left") then failure = "unsupported_edge" end
                else
                    if not M.await_vertical(ctx) then return "running" end
                    if not mover.ground_up_started then
                        if not p.move(nil, "x") then failure = "unsupported_edge" end
                        mover.ground_up_started = true
                    end
                    if not failure then
                        if p.move("up", "protected") then mover.rope_ground_up_attempted = true
                        else failure = "unsupported_edge" end
                    end
                end
            end
        elseif not failure and directional_phase(mover.phase) then
            local launched
            launched,failure=directional_launch_step(mover,ctx,world,character,edge,now,p,terrain)
            if launched then
                mover.phase,mover.phase_time,mover.jump_held="grab",now,true
                mover.airborne,mover.rope_grab_steer=nil,mover.runup_direction
            end
        elseif not failure and mover.phase == "align" then
            if character.on_ground == false then
                -- 起跳前先落回平台；不在地面时不推进相位，超时兜底。
                if not p.move(nil) then failure = "unsupported_edge" end
            else
                -- Anticipate the braking distance: waiting until ±8px from a
                -- rope at a platform edge lets residual speed carry us off it.
                local physics = ctx.game.character and ctx.game.character.physics
                local velocity_x = physics and physics.velocity and physics.velocity.x
                local delta = edge.x - character.x
                local stationary = type(velocity_x) == "number" and math.abs(velocity_x) <= 1
                    or type(velocity_x) ~= "number" and mover.rope_align_x ~= nil
                        and now > mover.rope_align_time and character.x == mover.rope_align_x
                mover.rope_align_x, mover.rope_align_time = character.x, now
                local braking = type(velocity_x) == "number" and delta * velocity_x > 0
                    and math.abs(delta) <= velocity_x * velocity_x / 1600 + 8
                if braking or (math.abs(delta) <= 8 and not stationary) then
                    mover.rope_align_wait = (mover.rope_align_wait or 0) + 1
                    if mover.rope_align_wait > 20 then failure = "rope_grab_failed"
                    elseif not p.move(nil) then failure = "unsupported_edge" end
                elseif math.abs(delta) > 8 then
                    mover.rope_align_wait = nil
                    if not p.move(delta > 0 and "right" or "left") then failure = "unsupported_edge" end
                else
                    local direction
                    if edge.destination-edge.x>6 then direction="right"
                    elseif edge.x-edge.destination>6 then direction="left" end
                    if mover.rope_drop_preheld~=nil then
                        if not mover.rope_drop_preheld then
                            if not p.move("down") then failure="unsupported_edge"
                            else
                                mover.rope_drop_preheld=true
                                mover.rope_drop_map=type(world.map_id)=="number" and world.map_id or nil
                                mover.rope_drop_generation=type(world.scene_generation)=="number"
                                    and world.scene_generation or nil
                            end
                        elseif not (p.move("down") and p.jump()) then
                            failure="unsupported_edge"
                        else
                            record_launch(mover,ctx,character)
                            mover.phase,mover.phase_time,mover.jump_held="grab",now,true
                            mover.airborne,mover.rope_align_wait=nil,nil
                        end
                    -- 同柱绳抓取：先按住上再起跳，避免上升段错过绳底。
                    elseif not (p.move(direction or "up") and p.jump()) then
                        failure="unsupported_edge"
                    else
                        record_launch(mover,ctx,character)
                        mover.phase,mover.phase_time,mover.jump_held="grab",now,true
                        mover.airborne,mover.rope_align_wait=nil,nil
                    end
                end
            end
        elseif not failure and mover.phase == "walkoff" then
            if character.on_ground == false then
                if mover.launch_x == nil then record_launch(mover, ctx, character, nil, "airborne_observation") end
                mover.phase, mover.phase_time, mover.airborne = "grab", now, true
                if not (p.move(nil, "x") and p.move("up")) then failure = "unsupported_edge" end
            else
                local direction
                if edge.destination > character.x then
                    direction = "right"
                elseif edge.destination < character.x then
                    direction = "left"
                else
                    local platforms = type(mover.graph) == "table" and mover.graph.platforms
                    local platform = type(platforms) == "table" and edge.from and platforms[edge.from] or nil
                    direction = type(platform) == "table" and platform.open_left and "left" or "right"
                end
                if not p.move(direction) then failure = "unsupported_edge" end
            end
        elseif not failure and mover.phase=="grab" then
            if mover.rope_grab_steer then
                local remaining=(edge.destination-character.x)*mover.runup_sign
                if remaining<=8 then
                    mover.rope_grab_steer=nil
                    if not p.move(nil, "x") then failure="unsupported_edge" end
                end
            end
            if not p.move(mover.rope_grab_steer or "up") then failure="unsupported_edge" end
            if not failure and mover.jump_held and now-mover.phase_time>=0.3 then
                p.jump(false)
                mover.jump_held,mover.release_tick=nil,ctx.tick.index
            end
            if character.on_ground==false then mover.airborne=true end
            if not failure and mover.airborne and character.on_ground==true then
                failure="rope_grab_failed"
            end
            local attached,attachment_node=false,nil
            if not failure and character.on_ground==false then
                attached=climb_step(mover,character,edge.destination,rope_at(mover.graph,edge.rope_index),
                    ctx.tick and ctx.tick.delta)
            end
            if not failure and not attached then
                attachment_node=static_rope_attachment(mover,ctx,character,edge,now)
                attached=attachment_node~=nil
            elseif attached or failure then
                mover.rope_static_node,mover.rope_static_x,mover.rope_static_y,
                    mover.rope_static_streak,mover.rope_static_since=nil,nil,nil,0,nil
            end
            if attached then
                if mover.jump_held then p.jump(false);mover.jump_held=nil end
                p.move(nil)
                mover.on_rope,mover.rope_index=true,edge.rope_index
                mover.rope_node=attachment_node and attachment_node.node or nil
                mover.phase="complete"
            end
        elseif not failure and mover.phase == "climb" then
            local target_y=mover.rope_preattached and edge.grab_y or edge.target_y
            local delta=target_y-character.y
            local leave=mover.climb_top_exit and mover.edges[mover.index+1] or nil
            local exit_platform=leave and leave.kind=="rope_leave" and leave.from==edge.to and leave.to or nil
            local exit_actual,exit_match
            if exit_platform then
                exit_actual,exit_match=terrain.platform_at(mover.graph,character.x,character.y,20,true)
            end
            local exit_candidates=exit_match and exit_match.candidates
            local exit_unique=not exit_candidates or not exit_candidates[2]
                or math.abs(exit_candidates[1].distance-exit_candidates[2].distance)>=0.001
            local native_top_exit=exit_platform~=nil and exit_actual==exit_platform and exit_unique
                and (character.on_ground==true or math.abs(character.x-edge.x)>10)
            if mover.rope_top_exit_platform then
                if not p.move(nil) then
                    failure="unsupported_edge"
                elseif character.on_ground==true then
                    if exit_actual==mover.rope_top_exit_platform and exit_unique then
                        mover.phase="complete"
                    else
                        failure="landing_mismatch"
                    end
                end
            elseif mover.climb_top_exit and native_top_exit then
                mover.rope_top_exit_platform=exit_platform
                if not p.move(nil) then failure="unsupported_edge"
                elseif character.on_ground==true then mover.phase="complete" end
            elseif math.abs(character.x-edge.x)>10 then
                failure="rope_mismatch"
            elseif mover.climb_top_exit then
                -- 绳顶退出：继续按上，等原版顶端逻辑让角色落到上层平台，或被顶端钳住不再移动。
                if character.on_ground == true then
                    p.move(nil)
                    mover.phase = "complete"
                else
                    if not p.move("up") then failure = "unsupported_edge" end
                    if not failure and character.y == mover.rope_last_y then
                        mover.rope_step_streak = (mover.rope_step_streak or 0) + 1
                        if mover.rope_step_streak >= 3 then p.move(nil); mover.phase = "complete" end
                    else
                        mover.rope_step_streak = 0
                    end
                    mover.rope_last_y = character.y
                    if not failure and mover.phase == "climb" and now - mover.progress_time >= 2 then
                        if math.abs(character.y - mover.progress_y) < 5 then failure = "no_progress" end
                        mover.progress_time, mover.progress_y = now, character.y
                    end
                end
            elseif edge.rope_portal and character.on_ground == true then
                failure = "rope_mismatch"
            elseif math.abs(delta) <= 6 then
                p.move(nil)
                if mover.rope_preattached then mover.rope_node=edge.to end
                mover.phase = "complete"
            elseif character.on_ground == true then
                failure = "rope_mismatch"
            else
                if not p.move(delta < 0 and "up" or "down") then
                    failure = "unsupported_edge"
                elseif character.y == mover.rope_last_y then
                    -- 附着时每 30ms 至少移动 3px；连续无变化说明已掉离绳梯。
                    mover.rope_step_streak = (mover.rope_step_streak or 0) + 1
                    if mover.rope_step_streak >= 3 then failure = "rope_mismatch" end
                else
                    mover.rope_step_streak = 0
                end
                mover.rope_last_y = character.y
                if not failure and now - mover.progress_time >= 2 then
                    if math.abs(character.y - mover.progress_y) < 5 then failure = "no_progress" end
                    mover.progress_time, mover.progress_y = now, character.y
                end
            end
        elseif not failure and mover.phase == "hop" then
            if not p.move(mover.leave_direction) then
                failure = "unsupported_edge"
            elseif mover.leave_preheld then
                if not p.jump() then
                    failure = "unsupported_edge"
                else
                    record_launch(mover, ctx, character)
                    mover.phase, mover.phase_time, mover.jump_held = "hop_flight", now, true
                    mover.hop_horizontal = true
                    mover.airborne = nil
                end
            else
                mover.leave_preheld = true
            end
        elseif not failure and mover.phase=="hop_flight" then
            local hop_direction="up"
            if mover.hop_clear_source then
                if math.abs(character.x-edge.x)<=12 then hop_direction=mover.leave_direction
                else mover.hop_clear_source=nil end
            end
            if hop_direction == "up" and mover.hop_horizontal then
                if not p.move(nil, "x") then failure="unsupported_edge" end
                mover.hop_horizontal = nil
            end
            if not failure and not p.move(hop_direction) then failure="unsupported_edge" end
            if not failure and mover.jump_held and now-mover.phase_time>=0.3 then
                p.jump(false)
                mover.jump_held,mover.release_tick=nil,ctx.tick.index
            end
            if character.on_ground==false then mover.airborne=true end
            if not failure and mover.airborne and character.on_ground==true then
                failure="rope_grab_failed"
            end
            local attached,attachment_node=false,nil
            if not failure and character.on_ground==false then
                attached=climb_step(mover,character,edge.destination,rope_at(mover.graph,edge.rope_index),
                    ctx.tick and ctx.tick.delta)
            end
            if not failure and not attached then
                attachment_node=static_rope_attachment(mover,ctx,character,edge,now)
                attached=attachment_node~=nil
            elseif attached or failure then
                mover.rope_static_node,mover.rope_static_x,mover.rope_static_y,
                    mover.rope_static_streak,mover.rope_static_since=nil,nil,nil,0,nil
            end
            local source_attachment
            if not failure and not attached and mover.on_rope==true
                and mover.rope_index==edge.from_rope_index then
                source_attachment=static_rope_attachment(mover,ctx,character,edge,now,
                    edge.from_rope_index,edge.x,"hop_source_static")
            end
            if source_attachment then
                if (mover.hop_source_recoveries or 0)<1 then
                    if mover.jump_held then
                        p.jump(false)
                        mover.jump_held,mover.release_tick=nil,ctx.tick.index
                    end
                    p.move(nil)
                    mover.hop_source_recoveries=(mover.hop_source_recoveries or 0)+1
                    mover.rope_node, mover.hop_clear_source=source_attachment.node,true
                    mover.phase,mover.phase_time,mover.leave_preheld,mover.airborne="hop",now,nil,nil
                    mover.hop_source_static_node,mover.hop_source_static_x,mover.hop_source_static_y,
                        mover.hop_source_static_streak,mover.hop_source_static_since=nil,nil,nil,0,nil
                else
                    mover.retries=1
                    failure="rope_grab_failed"
                end
            end
            if attached then
                if mover.jump_held then p.jump(false);mover.jump_held=nil end
                p.move(nil)
                mover.on_rope,mover.rope_index=true,edge.rope_index
                mover.rope_node=attachment_node and attachment_node.node or nil
                mover.phase="complete"
            end
        elseif not failure and mover.phase == "leave" then
            if character.on_ground == true then
                -- 爬绳顶端已经自然落到平台：直接校验落点，不再要求一次跳跃。
                local platform=terrain.platform_at(mover.graph,character.x,character.y,20)
                local target=mover.graph.platforms and mover.graph.platforms[edge.to]
                local native_top_landing=mover.leave_top_exit and target
                    and character.x>=target.left and character.x<=target.right
                if platform==edge.to and (math.abs(character.x-edge.destination)<=20 or native_top_landing) then
                    mover.phase="complete"
                else
                    failure = "landing_mismatch"
                end
            elseif math.abs(character.x - edge.x) > 10 then
                failure = "rope_mismatch"
            elseif mover.leave_top_exit then
                -- 落点与绳轴同列：不做无意义跳跃，按上到绳顶自然脱绳，落地后校验目标平台。
                if not p.move("up") then failure = "unsupported_edge" end
            elseif mover.leave_no_space then
                failure = "landing_mismatch"
            elseif not p.move(mover.leave_direction) then
                failure = "unsupported_edge"
            elseif mover.leave_preheld then
                if not p.jump() then
                    failure = "unsupported_edge"
                else
                    record_launch(mover, ctx, character)
                    mover.phase, mover.phase_time, mover.jump_held = "leave_flight", now, true
                    mover.airborne = nil
                end
            else
                mover.leave_preheld = true
            end
        elseif not failure and mover.phase == "leave_flight" then
            local leave_destination = mover.leave_target_x or edge.destination
            if character.on_ground == false then mover.airborne = true end
            if mover.airborne and character.on_ground == true then
                p.move(nil)
                if mover.jump_held then p.jump(false); mover.jump_held = nil end
                local platform = terrain.platform_at(mover.graph, character.x, character.y, 20)
                local target = mover.graph.platforms and mover.graph.platforms[edge.to]
                local safe_landing = mover.leave_same_axis and target
                    and character.x >= target.left + 30 and character.x <= target.right - 30
                if platform ~= edge.to or (not safe_landing
                    and (mover.leave_same_axis or math.abs(character.x - edge.destination) > 20)) then
                    failure = "landing_mismatch"
                else
                    mover.phase = "complete"
                end
            else
                local direction = mover.leave_direction
                if (direction == "right" and character.x >= leave_destination - 4)
                    or (direction == "left" and character.x <= leave_destination + 4) then
                    if not p.move(nil) then failure = "unsupported_edge" end
                elseif not p.move(direction) then
                    failure = "unsupported_edge"
                end
                if mover.jump_held and now - mover.phase_time >= 0.3 then
                    p.jump(false)
                    mover.jump_held = nil
                end
                if not failure and now - mover.progress_time >= 2 then
                    if math.abs(character.x - mover.progress_x) < 5 then failure = "no_progress" end
                    mover.progress_time, mover.progress_x = now, character.x
                end
            end
        end
        if failure then
            p.move(nil)
            if mover.jump_held then p.jump(false); mover.jump_held = nil; mover.release_tick = ctx.tick.index end
            local can_retry = true
            if edge.kind == "rope_grab" and failure == "rope_grab_failed" then
                local landed = character.on_ground and terrain.platform_at(mover.graph, character.x, character.y, 20)
                can_retry = landed == edge.from
                if not can_retry then mover.rope_retry_platform = landed end
            end
            if can_retry and failure ~= "timeout" and failure ~= "landing_mismatch"
                and failure ~= "rope_source_mismatch" and failure ~= "runup_unavailable"
                and mover.retries < 1 then
                mover.retries, mover.started, mover.airborne = mover.retries + 1, nil, nil
                return "running"
            end
            mover.on_rope,mover.rope_index,mover.rope_node=nil,nil,nil
            mover.status, mover.reason = "failed", failure
            return "failed", failure
        end
        if mover.phase == "complete" then
            p.move(nil)
            if mover.jump_held then p.jump(false); mover.jump_held = nil end
            if edge.kind == "rope_leave" then mover.on_rope,mover.rope_index,mover.rope_node=nil,nil,nil end
            mover.rope_preattached,mover.rope_drop_map,mover.rope_drop_generation=nil,nil,nil
            mover.index, mover.started, mover.retries, mover.airborne = mover.index + 1, nil, 0, nil
            if mover.index > #mover.edges then mover.status = "done"; return "done" end
        end
        return "running"
    end
    if edge.kind == "jumpup" or edge.kind == "downjump" or edge.kind == "drop" or edge.kind == "rope" then
        local p = ctx.game.player
        local terrain = require("lib.terrain")
        if type(edge.to) ~= "number" or (edge.kind ~= "drop" and type(edge.x) ~= "number") or (edge.kind == "rope" and (type(edge.rise) ~= "number" or edge.rise == 0)) then
            p.move(nil)
            if mover.jump_held then p.jump(false); mover.jump_held = nil; mover.release_tick = ctx.tick.index end
            mover.status, mover.reason = "failed", "invalid_edge"; return "failed", mover.reason
        end
        if mover.active_edges ~= mover.edges or mover.active_index ~= mover.index then
            mover.active_edges, mover.active_index, mover.edge_started = mover.edges, mover.index, now
            mover.airborne, mover.downjump_preheld = nil, nil
            -- Allow travel to a distant launch point without removing the overall deadline.
            local movement = ctx.game.character and ctx.game.character.movement
            local speed = movement and movement.max_speed
            if type(speed) ~= "number" or speed <= 0 or speed ~= speed or speed == math.huge then speed = 100 end
            local align_x = edge.kind == "drop" and edge.destination or edge.x
            mover.edge_timeout = 10 + 2 * math.abs(align_x - character.x) / speed
        end
        if not mover.started then
            if mover.retries == 0 then mover.edge_started = now; mover.airborne = nil end
            mover.started, mover.phase, mover.start_y = now, "align", character.y
            mover.rope_x, mover.rope_tick = nil, nil
            if edge.kind == "jumpup" and edge.x ~= edge.destination then
                mover.phase = "directional_prepare"
            end
            if edge.kind == "drop" then
                mover.progress_time, mover.progress_x, mover.progress_y = now, character.x, character.y
            end
        end
        local failure
        if edge.kind == "jumpup" and mover.runup_wall_x and character.on_ground == false then
            local physics = ctx.game.character and ctx.game.character.physics
            local velocity = physics and physics.velocity
            if velocity and type(velocity.x) == "number" and math.abs(velocity.x) < 1
                and math.abs(character.x - mover.runup_wall_x) <= 4 then
                mover.runup_wall_hit = {x=character.x, y=character.y, vx=velocity.x, vy=velocity.y}
            end
        end
        if (edge.kind == "jumpup" or edge.kind == "downjump" or edge.kind == "drop") and mover.phase ~= "align" and character.on_ground == false then mover.airborne = true end
        if now - mover.edge_started >= mover.edge_timeout then failure = "timeout" end
        if not failure and edge.kind == "downjump" and mover.phase_time
            and (mover.phase == "launch" or mover.phase == "wait")
            and not mover.airborne and character.on_ground == true
            and character.y - mover.start_y < 10 and now - mover.phase_time >= 0.8 then
            failure = "downjump_unavailable"
        end
        if not failure and directional_phase(mover.phase) then
            local launched
            launched,failure=directional_launch_step(mover,ctx,world,character,edge,now,p,terrain)
            if launched then
                mover.phase,mover.phase_time,mover.start_y,mover.jump_held="launch",now,character.y,true
                mover.airborne = nil
                local physics = ctx.game.character and ctx.game.character.physics
                if edge.from ~= edge.to and physics and physics.on_ground == true and finite_number(physics.update_id)
                    and world.map_id ~= nil and world.scene_generation ~= nil then
                    mover.jump_launch_observation = {update_id=physics.update_id, map_id=world.map_id,
                        scene_generation=world.scene_generation}
                end
            end
        elseif not failure and mover.phase == "align" then
            local tolerance = edge.kind == "rope" and 6 or 8
            local vertical = (edge.kind == "jumpup" and edge.x == edge.destination) or edge.kind == "downjump"
            local physics = vertical and ctx.game.character and ctx.game.character.physics
            local align_x = (physics and physics.x) or character.x
            if edge.kind ~= "drop" and math.abs(align_x - edge.x) > tolerance then
                if edge.kind == "rope" then mover.rope_x, mover.rope_tick = nil, nil end
                if not p.move(align_x < edge.x and "right" or "left") then failure = "unsupported_edge" end
            elseif edge.kind == "jumpup" then
                local moved = p.move(nil)
                if moved and vertical then
                    -- A neutral jump inherits the approach velocity until ground friction stops it.
                    if not physics or not physics.velocity or physics.velocity.x == nil then
                        mover.status, mover.reason = "failed", "character_unavailable"
                        return "failed", mover.reason
                    end
                    if not character.on_ground or physics.velocity.x ~= 0 then return "running" end
                end
                local ok = moved and p.jump()
                if not ok then failure = "unsupported_edge" else
                    record_launch(mover, ctx, character)
                    mover.phase, mover.phase_time, mover.start_y, mover.jump_held = "launch", now, character.y, true
                end
            elseif edge.kind == "downjump" then
                if not character.on_ground then return "running" end
                -- A prior edge can carry momentum; treat speeds below 1px/s as settled.
                if not physics or not physics.velocity or physics.velocity.x == nil then
                    failure = "character_unavailable"
                elseif math.abs(physics.velocity.x) >= 1 then
                    if not p.move(nil) then failure = "unsupported_edge" else
                        mover.downjump_preheld = nil
                        return "running"
                    end
                elseif not mover.downjump_preheld then
                    if not p.move("down") then failure = "unsupported_edge" else
                        mover.downjump_preheld = true
                        return "running"
                    end
                else
                    local ok = p.move("down") and p.jump()
                    if not ok then failure = "unsupported_edge" else
                        record_launch(mover, ctx, character)
                        mover.phase, mover.phase_time, mover.start_y, mover.jump_held = "launch", now, character.y, true
                    end
                end
            elseif edge.kind == "drop" then
                if not p.move(character.x < edge.destination and "right" or "left") then
                    failure = "unsupported_edge"
                else
                    mover.phase, mover.phase_time, mover.start_y = "launch", now, character.y
                end
            else
                local physics = ctx.game.character and ctx.game.character.physics
                local velocity = physics and physics.velocity and physics.velocity.x
                local stable = type(velocity) == "number" and math.abs(velocity) <= 1
                    or type(velocity) ~= "number" and mover.rope_x ~= nil
                        and ctx.tick.index ~= mover.rope_tick and character.x == mover.rope_x
                mover.rope_x, mover.rope_tick = character.x, ctx.tick.index
                if not stable then
                    if not p.move(nil) then failure = "unsupported_edge" end
                else
                    local ropes = mover.graph and mover.graph.ropes
                    local rope = ropes and ropes[edge.rope_index]
                    if edge.rise < 0 and rope and type(rope.y2) == "number" and character.y - rope.y2 > 10 then
                        if not p.jump() then failure = "unsupported_edge" else
                            record_launch(mover, ctx, character)
                            mover.phase, mover.phase_time, mover.start_y, mover.jump_held = "rope_grab", now, character.y, true
                            if not p.move("up") then failure = "unsupported_edge" end
                        end
                    else
                        mover.phase, mover.start_y = "climb", character.y
                        mover.progress_time, mover.progress_y = now, character.y
                        if not p.move(edge.rise < 0 and "up" or "down") then failure = "unsupported_edge" end
                    end
                end
            end
        elseif not failure and mover.phase == "rope_grab" then
            if now - mover.phase_time >= 2 then
                failure = "rope_grab_failed"
            elseif not p.move("up") then
                failure = "unsupported_edge"
            elseif not character.on_ground and mover.start_y - character.y >= 10 then
                if mover.jump_held then p.jump(false); mover.jump_held = nil end
                mover.phase = "climb"
                mover.progress_time, mover.progress_y = now, character.y
            elseif mover.jump_held and now - mover.phase_time >= 0.3 then
                p.jump(false); mover.jump_held = nil
            end
        elseif not failure and edge.kind == "jumpup" and mover.runup_direction
            and (mover.phase == "launch" or mover.phase == "wait") then
            local landed
            if character.on_ground == true and mover.airborne then
                landed = terrain.platform_at(mover.graph, character.x, character.y, 20) == edge.to
                if not landed then failure = "landing_mismatch" end
            elseif not mover.airborne and mover.launch_source == "jump_command" then
                -- A whole jump can occur between Lua ticks. Only a fresh physical
                -- contact on the unique intended platform can replace the airborne sample.
                local launch = mover.jump_launch_observation
                local physics = ctx.game.character and ctx.game.character.physics
                if launch and launch.map_id == world.map_id and launch.scene_generation == world.scene_generation
                    and physics and physics.on_ground == true and finite_number(physics.update_id)
                    and physics.update_id > launch.update_id then
                    local x, target = physics.x, edge.directional_launch.target
                    if x and x >= target.left and x <= target.right then
                        local platform, match = terrain.platform_at(mover.graph, x, physics.y, 20, true)
                        landed = platform == edge.to and match and not match.ambiguous
                    end
                end
            end
            if not failure and (landed or (mover.phase == "launch" and now - mover.phase_time >= 0.3)) then
                if mover.jump_held then p.jump(false); mover.jump_held = nil; mover.release_tick = ctx.tick.index end
                mover.phase = landed and "complete" or "wait"
            elseif not failure and mover.phase == "wait" and character.on_ground == false then
                if not p.move(mover.runup_direction) then failure = "unsupported_edge" end
            end
        elseif not failure and mover.phase == "launch" then
            if edge.kind == "drop" then
                local height_trigger = character.y - mover.start_y >= 10
                local still_on_source
                if height_trigger and character.on_ground == true then
                    local platform, match = terrain.platform_at(mover.graph, character.x, character.y, 20, true)
                    still_on_source = platform ~= nil and platform == edge.from and unique_projection(match)
                end
                if character.on_ground == false or (height_trigger and not still_on_source) then
                    if character.on_ground == false and mover.launch_x == nil then
                        record_launch(mover, ctx, character, nil, "airborne_observation")
                    end
                    p.move(nil)
                    mover.phase = "wait"
                else
                    local direction = character.x < edge.destination and "right" or "left"
                    if not p.move(direction) then failure = "unsupported_edge"
                    elseif now - mover.progress_time >= 2 then
                        if math.abs(character.x - mover.progress_x) < 5
                            and math.abs(character.y - mover.progress_y) < 5 then
                            failure = "no_progress"
                        else
                            mover.progress_time, mover.progress_x, mover.progress_y = now, character.x, character.y
                        end
                    end
                end
            elseif now - mover.phase_time >= 0.3
                or (edge.kind == "jumpup" and character.y < mover.start_y - 10) then
                p.move(nil)
                if mover.jump_held then p.jump(false); mover.jump_held = nil; mover.release_tick = ctx.tick.index end
                mover.phase = "wait"
            end
        elseif not failure and mover.phase == "climb" then
            -- 爬升中持续按住方向；只有落到目标平台才完成，落到别的平台报 landing_mismatch。
            if math.abs(character.x - edge.x) > 6 then
                failure = "rope_mismatch"
            else
                local platform = character.on_ground == true
                    and terrain.platform_at(mover.graph, character.x, character.y, 20) or nil
                if character.on_ground == true and platform == edge.to then
                    p.move(nil)
                    mover.phase = "complete"
                else
                    if character.on_ground == true and platform ~= nil and platform ~= edge.from then
                        failure = "landing_mismatch"
                    end
                    if not failure then
                        if not p.move(edge.rise < 0 and "up" or "down") then failure = "unsupported_edge"
                        elseif now - mover.progress_time >= 2 then
                            if math.abs(character.y - mover.progress_y) < 5 then failure = "no_progress" end
                            mover.progress_time, mover.progress_y = now, character.y
                        end
                    end
                end
            end
        elseif not failure and mover.phase == "settle" then
            if character.on_ground == true or now - mover.phase_time >= 0.3 then mover.phase = "complete" end
        elseif not failure and mover.phase == "wait" then
            if character.on_ground == false then
                if edge.kind == "drop" and mover.launch_x == nil then
                    record_launch(mover, ctx, character, nil, "airborne_observation")
                end
                mover.airborne = true
            end
            if character.on_ground == true and mover.airborne then
                local platform, match = terrain.platform_at(mover.graph, character.x, character.y, 20,
                    edge.kind == "drop")
                if platform ~= edge.to or (edge.kind == "drop" and (platform == edge.from
                    or not unique_projection(match) or math.abs(character.x - edge.destination) > 20)) then
                    failure = "landing_mismatch"
                elseif edge.kind == "drop" or edge.kind == "jumpup" or character.y - mover.start_y >= 10 then
                    mover.phase = "complete"
                end
            end
            if not failure and mover.phase == "wait" and edge.kind == "drop" and now - mover.progress_time >= 2 then
                if math.abs(character.x - mover.progress_x) < 5
                    and math.abs(character.y - mover.progress_y) < 5 then
                    failure = "no_progress"
                else
                    mover.progress_time, mover.progress_x, mover.progress_y = now, character.x, character.y
                end
            end
        end
        if failure then
            p.move(nil)
            mover.downjump_preheld = nil
            if mover.jump_held then p.jump(false); mover.jump_held = nil; mover.release_tick = ctx.tick.index end
            if failure ~= "timeout" and failure ~= "landing_mismatch" and failure ~= "downjump_unavailable"
                and failure ~= "runup_unavailable" and mover.retries < 1 then
                mover.retries, mover.started, mover.airborne = mover.retries + 1, nil, nil
                if edge.kind == "jumpup" then reset_edge_diagnostics(mover) end
                return "running"
            end
            mover.status, mover.reason = "failed", failure; return "failed", failure
        end
        if mover.phase == "complete" then
            p.move(nil); mover.index, mover.started, mover.retries, mover.airborne = mover.index + 1, nil, 0, nil
            if mover.index > #mover.edges then mover.status = "done"; return "done" end
        end
        return "running"
    end
    if not mover.started then
        mover.started, mover.progress_time, mover.progress_x = now, now, character.x
        mover.airborne = false
    end
    local arrived = edge.kind == "walk" and math.abs(character.x - edge.destination) <= 12
    if edge.kind == "step" then
        if character.on_ground == true then
            local platform = require("lib.terrain").platform_at(mover.graph, character.x, character.y, 20)
            arrived = platform == edge.to
            if not arrived and (mover.airborne or (platform and edge.from and platform ~= edge.from)) then
                M.stop(mover)
                mover.status, mover.reason = "failed", "landing_mismatch"
                return mover.status, mover.reason
            end
        elseif character.on_ground == false then
            mover.airborne = true
        end
    end
    if arrived then
        game.player.move(nil)
        mover.index, mover.started, mover.retries = mover.index + 1, nil, 0
        if mover.index > #mover.edges then mover.status = "done"; return "done" end
        return "running"
    end
    if now - mover.started >= 10 then
        reason = "timeout"
    elseif now - mover.progress_time >= 2 then
        if math.abs(character.x - mover.progress_x) < 5 then reason = "no_progress" end
        mover.progress_time, mover.progress_x = now, character.x
    end
    if reason then
        game.player.move(nil)
        if mover.retries < 1 then
            mover.retries, mover.started = mover.retries + 1, nil
            return "running"
        end
        mover.status, mover.reason = "failed", reason
        return "failed", reason
    end
    if not ctx.game.player.move(character.x < edge.destination and "right" or "left") then
        game.player.move(nil)
        mover.status, mover.reason = "failed", "unsupported_edge"
        return "failed", mover.reason
    end
    return "running"
end

function M.step(mover, ctx, world)
    local status, reason = step(mover, ctx, world)
    if status == "failed" and not mover.last_failure then
        local edge = mover.edges and mover.edges[mover.index]
        local character = world and world.character
        local platform, landing_match
        if character and character.on_ground == true and mover.graph then
            platform, landing_match = require("lib.terrain").platform_at(
                mover.graph, character.x, character.y, 20, true)
        end
        local leaving = type(edge) == "table" and edge.kind == "rope_leave"
        local rope = leaving and rope_at(mover.graph, edge.rope_index) or nil
        local platforms = mover.graph and mover.graph.platforms
        local source = type(edge) == "table" and platforms and platforms[edge.from] or nil
        local target = type(edge) == "table" and platforms and platforms[edge.to] or nil
        local target_y
        if target and character and target.segments then
            for i = 1, #target.segments, 4 do
                local a, b, y1, y2 = target.segments[i], target.segments[i+1], target.segments[i+2], target.segments[i+3]
                local x = edge.destination
                if type(x) == "number" and x >= a and x <= b then
                    target_y = a == b and y1 or y1 + (x-a)*(y2-y1)/(b-a); break
                end
            end
        end
        mover.last_failure = {
            reason = reason, kind = type(edge) == "table" and edge.kind or nil,
            from = type(edge) == "table" and edge.from or nil, to = type(edge) == "table" and edge.to or nil,
            x = type(edge) == "table" and edge.x or nil, destination = type(edge) == "table" and edge.destination or nil,
            rise = type(edge) == "table" and edge.rise or nil,
            provenance = type(edge) == "table" and edge.provenance or nil,
            source_left = source and source.left, source_right = source and source.right,
            target_left = target and target.left, target_right = target and target.right,
            landing_platform = platform,
            landing_distance = landing_match and landing_match.distance,
            landing_ambiguous = landing_match and landing_match.ambiguous,
            landing_candidates = landing_match and landing_match.candidates,
            landing_x = character and character.x, landing_y = character and character.y,
            phase = mover.phase, attempts = (mover.retries or 0) + 1,
            actual_platform = mover.rope_retry_platform,
            grab_attempted = type(edge) == "table" and edge.kind == "rope_grab"
                and (mover.launch_source ~= nil or mover.rope_ground_up_attempted == true),
            grab_start_phase = mover.rope_grab_start_phase, grab_y = type(edge) == "table" and edge.grab_y or nil,
            runup_target = mover.runup_target, runup_speed = mover.runup_observed_speed,
            runup_min_speed = mover.runup_min_speed,
            runup_launch_x = mover.runup_launch_x,
            runup_distance = mover.runup_target and mover.runup_launch_x
                and math.abs(mover.runup_launch_x-mover.runup_target) or nil,
            runup_available_distance = mover.runup_available_distance,
            launch_direction = mover.runup_direction,
            launch_contract_source = mover.runup_contract_source,
            launch_model_speed = mover.runup_model_speed,
            launch_model_jump_height = mover.runup_model_jump_height,
            launch_x = mover.launch_x or mover.runup_launch_at, launch_y = mover.launch_y,
            launch_speed = mover.launch_speed or mover.runup_launch_speed,
            launch_source = mover.launch_source,
            jump_hp_loss = mover.jump_hp_loss,
            launch_min_speed = mover.runup_min_speed,
            launch_velocity_x = mover.launch_velocity_x, launch_velocity_y = mover.launch_velocity_y,
            launch_lead = mover.runup_lead, wall_x = mover.runup_wall_x, wall_hit = mover.runup_wall_hit,
            rope_index = type(edge) == "table" and edge.rope_index or nil,
            shortcut_id = type(edge) == "table" and edge.shortcut_id or nil,
            portal_name = type(edge) == "table" and edge.name or nil,
            portal_target_name = type(edge) == "table" and edge.target_name or nil,
            portal_target_y = type(edge) == "table" and edge.target_y or nil,
            rope_top = rope and math.min(rope.y1, rope.y2), rope_bottom = rope and math.max(rope.y1, rope.y2),
            target_y = target_y,
            leave_target_x = leaving and mover.leave_target_x or nil,
            leave_top_exit = leaving and mover.leave_top_exit or nil,
            detail = reason == "runup_unavailable" and mover.runup_failure_detail or nil,
            on_ground = character and character.on_ground,
            velocity_x = ctx and ctx.game and ctx.game.character and ctx.game.character.physics
                and ctx.game.character.physics.velocity and ctx.game.character.physics.velocity.x,
            velocity_y = ctx and ctx.game and ctx.game.character and ctx.game.character.physics
                and ctx.game.character.physics.velocity and ctx.game.character.physics.velocity.y,
        }
    end
    return status, reason
end

return M
