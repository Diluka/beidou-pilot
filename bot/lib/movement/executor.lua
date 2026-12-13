-- movement 执行体：同图 A→B 的闭环导航，或接近并通过一个指定跨图门户。
--
-- 只持有 move 槽，只写移动输入；规划与重规划调用 lib.terrain 纯函数，
-- 执行体负责目标解析、执行位置、观测、偏差/失败恢复和终态上报。
-- 跨会话只通过 env.read/publish/event 读写扁平标量，不直接调用调度会话。
local protocol = require("lib.agent.protocol")
local hunt_order = require("lib.agent.hunt_order")
local band = require("lib.hunt.band")
local jump_throw = require("lib.combat.jump_throw")
local terrain = require("lib.terrain")
local edges = require("lib.movement.edges")
local crossing = require("lib.movement.crossing")
local movement_graph = require("lib.movement.graph")

local M = {}

local SUPPORTED_EDGES = {
    walk = true,
    step = true,
    jumpup = true,
    horizontal_jump = true,
    drop = true,
    downjump = true,
    rope_grab = true,
    rope_climb = true,
    rope_leave = true,
    portal = true,
}
local ARRIVAL_TOLERANCE = 12
local EDGE_TOLERANCE = 12
local NO_PROGRESS_TICKS = 20
-- 施法会锁住水平位移；最多额外容纳一秒的动作锁，持续卡住仍按原重试上限退出。
local ACTION_GRACE_TICKS = 30
local SETTLE_SECONDS = 0.35
local SETTLE_REARM = 72
local MAX_ATTEMPTS = 3
local MAX_REPLANS = 12
local TASK_LOST_MS = 2000
local STATE_INTERVAL = 0
local AVOID_TTL = 60
local MAX_INTERRUPTS = 3
local EDGE_RETRY_OFFSETS = {12, -12, 24, -24}
local NON_RETRYABLE_FAILURES = {
    runup_unavailable = true,
    downjump_unavailable = true,
    downjump_blocked = true,
    unsupported_edge = true,
    invalid_edge = true,
}

local function scalar(value)
    local kind = type(value)
    return kind == "boolean" or kind == "number" or kind == "string"
end

local function flat(value)
    if type(value) ~= "table" then return false end
    for key, item in pairs(value) do
        if type(key) ~= "string" or not scalar(item) then return false end
    end
    return true
end

local function edge_key(edge)
    if edge.kind == "portal" then return edge.shortcut_id end
    return tostring(edge.from) .. ":" .. tostring(edge.to)
end

local function finite(value)
    return type(value) == "number" and value == value and math.abs(value) < math.huge
end

local function jump_contract_usable(edge)
    if edge.kind ~= "jumpup" and edge.kind ~= "horizontal_jump" then return true end
    local contract = edge.directional_launch
    if type(contract) == "table" and contract.unavailable == nil
        and finite(contract.start_x) and finite(contract.launch_x) then
        return true
    end
    return edge.kind == "jumpup" and edge.x == edge.destination
end

local function platform_height(platform, x)
    if type(platform) ~= "table" or type(platform.segments) ~= "table" then return nil end
    local segments = platform.segments
    for index = 1, #segments, 4 do
        local left, right, y1, y2 = segments[index], segments[index + 1], segments[index + 2], segments[index + 3]
        if finite(left) and finite(right) and x >= left and x <= right then
            if left == right then return y1 end
            return y1 + (y2 - y1) * (x - left) / (right - left)
        end
    end
    return nil
end

local function rope_at(graph, character)
    if not graph or type(graph.ropes) ~= "table" or not finite(character.x) or not finite(character.y) then
        return nil
    end
    for _, rope in ipairs(graph.ropes) do
        local top, bottom = math.min(rope.y1, rope.y2), math.max(rope.y1, rope.y2)
        if math.abs(rope.x - character.x) <= 10 and character.y >= top - 10 and character.y <= bottom + 10 then
            return rope
        end
    end
    return nil
end

local function leave_rope_plan(state, graph, character)
    local rope = state.rope_index and graph.ropes[state.rope_index] or rope_at(graph, character)
    if not rope then return false, "on_rope_unknown" end
    state.rope_index = rope.index
    local bottom = math.max(rope.y1, rope.y2)
    local target, target_y
    for index, platform in ipairs(graph.platforms) do
        local y = platform_height(platform, rope.x)
        if finite(y) and math.abs(y - bottom) <= 120 then
            if target == nil or math.abs(y - bottom) < math.abs(target_y - bottom) then
                target, target_y = index, y
            end
        end
    end
    if not target then return false, "on_rope_no_exit" end
    local platform = graph.platforms[target]
    local destination = math.max(platform.left + 8, math.min(platform.right - 8, rope.x))
    state.plan = {{kind = "rope_leave", from = 0, to = target, x = rope.x, destination = destination,
        rise = target_y - character.y, rope_index = rope.index}}
    state.edge_index = 1
    state.edge_state = {started_at = 0, last_x = character.x, no_progress = 0}
    state.on_rope = true
    return true
end

local function cleanup_avoid(state, now)
    local avoid = state.avoid
    if type(avoid) ~= "table" then return end
    for key, expiry in pairs(avoid) do
        if type(expiry) ~= "number" or now >= expiry then avoid[key] = nil end
    end
end

local function event(env, topic, value, options)
    if type(env.event) ~= "function" or not flat(value) then return end
    env.event(topic, value, options or {level = "normal", ttl_ms = protocol.RESULT_TTL_MS})
end

local function publish(env, topic, value, ttl_ms)
    if type(env.publish) ~= "function" or not flat(value) then return end
    env.publish(topic, value, ttl_ms or protocol.STATE_TTL_MS)
end

local function player(env)
    return env.player
end

local function release_move(env)
    local api = player(env)
    if not api then return end
    api.move(nil)
end

local function release_owned(env)
    local api = player(env)
    if not api then return end
    if type(api.stop) == "function" then
        api.stop("owned")
    else
        api.move(nil, "x")
    end
end

-- 地面对齐仍然是行走；从准备起跳/按门到落脚，以及抓、爬、离绳之间都不能换边。
local function committed(state)
    local ml = state.edge_state and state.edge_state.ml
    if ml then return ml.phase ~= "align" or not state.grounded end
    local edge = state.plan and state.plan[state.edge_index]
    return state.on_rope and edge and edge.kind:match("^rope") ~= nil
end

local function state_value(state, phase, reason)
    local value = {
        task_id = state.task_id,
        executor = "movement",
        phase = phase or state.phase or "idle",
        x = state.x,
        y = state.y,
        platform = state.platform,
        attempts = state.attempts or 0,
        replans = state.replans or 0,
    }
    if reason ~= nil then value.reason = tostring(reason) end
    local edge = state.plan and state.edge_index and state.plan[state.edge_index]
    if edge then value.edge = tostring(edge.kind) end
    local holder = state.edge_state
    if holder and holder.ml and holder.ml.phase then value.edge_phase = tostring(holder.ml.phase) end
    if state.params.avoid_damage or state.params.hunt then
        value.goal_id, value.request_id = state.params.goal_id, state.params.request_id
        value.map_id, value.scene_generation = state.task_map_id, state.graph_generation
        if phase == "executing" then value.walk_to = state.walk_to end
    end
    if state.params.hunt then
        value.hunt_version = state.hunt_order_version or 0
        if state.assignment then
            value.scope_seq, value.coord_revision = state.assignment.scope_seq, state.assignment.revision
            value.applied_version = state.applied_version
        end
        value.on_rope = state.on_rope == true
        value.can_redirect = state.grounded == true and not state.jump and not committed(state)
        if phase == "jump_throw" or phase == "holding" and reason == state.jump_reason then
            value.jump_id = state.jump_id
        end
        -- 把实际走不通的边同步给选点和探路，避免指挥连续选择同一条封路后的怪群。
        if next(state.avoid) then
            local keys = {}
            for key in pairs(state.avoid) do keys[#keys + 1] = key end
            table.sort(keys)
            value.blocked_edges = table.concat(keys, ",")
        end
        if state.finishing_edge and phase ~= "stopped" then
            value.phase, value.reason, value.walk_to = "executing", "finishing_edge", nil
        else
            value.target_id = state.target_id
        end
    end
    return value
end

local function publish_state(state, env, phase, reason)
    state.phase = phase or state.phase
    if not state.task_id then return end
    if STATE_INTERVAL > 0 and state.last_state_at and env.now - state.last_state_at < STATE_INTERVAL then return end
    state.last_state_at = env.now
    publish(env, protocol.state_topic("movement"), state_value(state, phase, reason),
        state.walk_to and protocol.ESCORT_TTL_MS or protocol.STATE_TTL_MS)
end

-- 狩猎可能在跨平台动作中丢失指挥或观察，此时还要撤回本会话按住的跳跃。
local function wait_for_input(state, env, phase, reason)
    if state.jump then state.jump, state.jump_reason = nil, "jump_interrupted" end
    if state.params.hunt then release_owned(env) else release_move(env) end
    publish_state(state, env, phase, reason)
    return true
end

local function finish(state, env, status, reason)
    local task_id = state.task_id
    if state.jump then state.jump, state.jump_reason = nil, "jump_interrupted" end
    local releasing = state.crossing and not crossing.released(env.player)
    release_owned(env)
    if releasing then
        state.finishing = state.finishing or {status = status, reason = reason, since = env.now}
        if status == "cancelled" then state.finishing.status, state.finishing.reason = status, reason end
        if env.now - state.finishing.since < 3 then
            publish_state(state, env, "releasing", reason)
            return
        end
        status, reason = "failed", "portal_release_unconfirmed"
    end
    if status == "arrived" and state.params.position_topic then
        state.plan, state.edge_index, state.edge_state = nil, nil, nil
        publish_state(state, env, "holding", "in_position")
        return
    end
    if task_id and state.params.hunt and (status == "arrived" or status == "blocked") then
        state.plan, state.edge_index, state.edge_state = nil, nil, nil
        if status == "blocked" then state.blocked_reason = reason end
        publish_state(state, env, status, reason)
        return
    end
    if task_id then
        if state.params.avoid_damage or state.params.hunt then publish_state(state, env, "stopped", reason) end
        local value = {
            task_id = task_id,
            executor = "movement",
            status = status,
            reason = reason or "",
            x = state.x,
            y = state.y,
            elapsed_ms = math.floor((env.now - state.started_at) * 1000),
            hp_loss = state.hp_loss,
        }
        event(env, protocol.result_topic("movement"), value)
        event(env, "movement.result", value)
    end
    state.finished_task_id = task_id
    state.crossing, state.finishing = nil, nil
    state.on_rope, state.rope_index, state.rope_node = false, nil, nil
    state.task_id, state.params, state.task_map_id = nil, nil, nil
    state.phase, state.plan, state.edge_index, state.edge_state = "idle", nil, nil, nil
    state.attempts, state.replans, state.graph, state.graph_generation = 0, 0, nil, nil
    state.task_missing_since, state.last_x, state.no_progress = nil, nil, 0
    state.result_sent = true
end

local function accept_task(state, fact, env)
    if state.finished_task_id and state.finished_task_id ~= fact.task_id then
        state.finished_task_id = nil
    end
    if state.task_id and state.task_id ~= fact.task_id then
        finish(state, env, "cancelled", "superseded")
    end
    state.task_id = fact.task_id
    state.jump_id, state.jump_reason = nil, nil
    state.hunt_order_version, state.applied_version, state.blocked_reason, state.target_id = nil, nil, nil, nil
    state.assignment, state.target_scope = nil, nil
    state.params = {
        hunt = fact.hunt,
        maintenance = fact.maintenance,
        goal_kind = fact.goal_kind,
        rope = fact.rope,
        x = tonumber(fact.x),
        y = tonumber(fact.y),
        platform = tonumber(fact.platform),
        tolerance = tonumber(fact.tolerance) or ARRIVAL_TOLERANCE,
        stay_after_arrival = fact.stay_after_arrival == true,
        position_topic = fact.position_topic,
        goal_id = fact.goal_id,
        avoid_damage = fact.avoid_damage,
        request_id = fact.request_id,
    }
    state.task_map_id = fact.map_id
    if fact.goal_kind == "crossing" then
        state.crossing = {from = fact.map_id, to = fact.target_map_id, name = fact.portal, x = fact.x, y = fact.y}
        state.params.tolerance = 6
    end
    state.walk_to, state.brake, state.last_brake_x = nil, nil, nil
    state.retry_x = nil
    state.started_at, state.hp_loss, state.previous_hp = env.now, nil, nil
    state.phase = "starting"
    state.plan, state.edge_index, state.edge_state = nil, nil, nil
    state.attempts, state.replans = 0, 0
    state.graph, state.graph_generation = nil, nil
    state.task_missing_since, state.last_x, state.no_progress = nil, nil, 0
    state.last_state_at = nil
    state.avoid = state.avoid or {}
    state.block_hints = {}
    if type(fact.block) == "string" and fact.block ~= "" then
        for pair in fact.block:gmatch("[^,;%s]+") do
            if pair:match("^%d+:%d+$") then
                state.avoid[pair] = math.huge
                state.block_hints[#state.block_hints + 1] = pair
            end
        end
    end
    state.edge_attempts, state.edge_offset, state.interrupts = 0, 0, 0
    state.edge_misses = {}
    state.last_hp = nil
    state.on_rope, state.rope_index, state.rope_node = false, nil, nil
    publish(env, protocol.ack_topic("movement"), {
        task_id = state.task_id,
        executor = "movement",
        session_id = tostring(env.script_id or ""),
        state = "running",
    }, protocol.ACK_TTL_MS)
    event(env, "movement.accept", {task_id = state.task_id, goal_kind = state.params.goal_kind})
    return true
end

local function read_task(env)
    local fact = env.read(protocol.task_topic("movement"))
    if type(fact) ~= "table" or type(fact.value) ~= "table" then return nil end
    local value = fact.value
    if value.executor ~= "movement" or type(value.task_id) ~= "string" then return nil end
    return {fact = fact, value = value}
end

local function read_control(env)
    local fact = env.read(protocol.control_topic("movement"))
    if type(fact) ~= "table" or type(fact.value) ~= "table" then return nil end
    return fact.value
end

local function ensure_graph(state, world, scene)
    if not scene.terrain.navigation then return nil, "terrain_unavailable" end
    if state.graph and state.graph_generation == world.scene_generation then return state.graph end
    local graph, reason = movement_graph.build(scene.terrain, world.map_id)
    if not graph then return nil, reason or "terrain_invalid" end
    state.graph, state.graph_generation = graph, world.scene_generation
    state.plan, state.edge_index, state.edge_state = nil, nil, nil
    state.avoid = {}
    for _, pair in ipairs(state.block_hints or {}) do state.avoid[pair] = math.huge end
    state.edge_attempts, state.edge_offset, state.interrupts = 0, 0, 0
    state.on_rope, state.rope_index, state.rope_node = false, nil, nil
    return graph
end

local function target_platform(graph, params)
    if params.goal_kind == "platform" then
        if type(params.platform) ~= "number" or not graph.platforms[params.platform] then
            return nil, "target_platform_unknown"
        end
        return params.platform
    end
    if type(params.x) ~= "number" or type(params.y) ~= "number" then return nil, "invalid_target" end
    local platform = terrain.platform_at(graph, params.x, params.y, graph.model.stand_height)
    if not platform then return nil, "target_platform_unknown" end
    return platform
end

local function params_goal_x(state)
    if type(state.params.x) == "number" then return state.params.x end
    return nil
end

local function arrived(state, character, platform, goal_platform)
    local params = state.params
    if params.rope then
        return character.on_rope == true and not character.on_ground and state.rope_index == params.rope
            and math.abs(character.x - params.x) <= 10 and math.abs(character.y - params.y) <= 6
    end
    if character.platform ~= goal_platform then return false end
    local goal_x = params_goal_x(state)
    if goal_x == nil then return false end
    return math.abs(character.x - goal_x) <= state.params.tolerance and character.on_ground ~= false
        and (state.params.leave_rope or band.inside(state.assignment, character.x))
end

local function plan_walk(state, character, goal_x, now)
    state.plan = {{kind = "walk", from = character.platform, to = character.platform, x = character.x,
        destination = goal_x}}
    state.edge_index, state.edge_state = 1, {started_at = now, last_x = character.x, no_progress = 0}
    return true, "planned"
end

local function plan_from(state, graph, character, goal_platform, env)
    local goal_x = params_goal_x(state)
    if goal_x == nil then return false, "target_x_missing" end
    if goal_platform and character.platform == goal_platform then
        -- 调用方已核对到达；离终点很近但尚未过分界线时仍需继续走。
        -- 同平台也可能借两扇门绕经另一层回到远端。
        if #graph.shortcuts == 0 then
            return plan_walk(state, character, goal_x, env.now)
        end
    end
    local plan_options = {blocked = state.avoid, start_x = character.x, allow_overhead_drop = true,
        allow_walkoff_drop = true, action_penalty = 0.75, current_attributes = true}
    if state.params.rope then
        plan_options.rope_target = {index = state.params.rope, y = state.params.y}
    else
        -- 有快捷门时按真实起终点比较门和普通边；普通地图保留原来的末段代价。
        plan_options.goal_x = #graph.shortcuts > 0 and {[goal_platform] = goal_x} or goal_x
    end
    -- 轻功/加速等会改变实际 SPEED/JUMP；规划必须使用当前角色模型，而不是静态模板。
    local motion = type(env.movement) == "function" and env.movement() or nil
    if type(motion) == "table" then
        if type(motion.max_speed) == "number" and motion.max_speed > 0 then
            plan_options.speed = motion.max_speed
        end
        if type(motion.max_jump_height) == "number" and motion.max_jump_height > 0 then
            plan_options.max_jump_height = motion.max_jump_height
        end
        state.motion = {speed = plan_options.speed, jump = plan_options.max_jump_height}
    end
    local edges, reason = terrain.plan(graph, character.platform, goal_platform, plan_options)
    if not edges then return false, reason or "no_path" end
    if #edges == 0 and character.platform == goal_platform then return plan_walk(state, character, goal_x, env.now) end
    if #edges == 0 then return false, "no_path" end
    for _, edge in ipairs(edges) do
        if not SUPPORTED_EDGES[edge.kind] then
            return false, "unsupported_edge:" .. tostring(edge.kind)
        end
        if not jump_contract_usable(edge) then
            local key = edge_key(edge)
            state.avoid[key] = env.now + AVOID_TTL
            event(env, "movement.edge_avoid", {
                task_id = state.task_id,
                key = key,
                kind = edge.kind,
                reason = "unsupported_contract",
                ttl = AVOID_TTL,
            })
            return false, "unsupported_contract:" .. tostring(edge.kind)
        end
    end
    state.plan, state.edge_index = edges, 1
    state.edge_state = {started_at = env.now, last_x = character.x, no_progress = 0}
    return true, "planned"
end

local function replan(state, env, reason)
    release_move(env)
    event(env, "movement.replan", {
        task_id = state.task_id,
        reason = tostring(reason or "unknown"),
        x = state.x,
        y = state.y,
        platform = state.platform,
        edge = state.plan and state.edge_index and state.plan[state.edge_index]
            and tostring(state.plan[state.edge_index].kind) or nil,
    })
    state.replans = state.replans + 1
    if state.replans > MAX_REPLANS then
        finish(state, env, "blocked", "replan_limit")
        return false
    end
    state.plan, state.edge_index, state.edge_state = nil, nil, nil
    publish_state(state, env, "replanning", reason)
    return true
end

local function m2_edge_step(state, env, world, character, graph, edge)
    local holder = state.edge_state
    if not holder or not holder.ml then
        holder = {ml = edges.new(edge, graph, character, env.now, {
            offset = state.edge_offset or 0,
            rope_active = state.on_rope == true,
            rope_index = state.rope_index,
            rope_node = state.rope_node,
            portal_ready_at = state.portal_ready_at,
            motion = state.motion,
        })}
        state.edge_state = holder
        event(env, "movement.edge_start", {
            task_id = state.task_id,
            kind = edge.kind,
            from = edge.from,
            to = edge.to,
            x = character.x,
            y = character.y,
            platform = character.platform,
            rope_active = state.on_rope == true and 1 or 0,
        })
    end
    local velocity = type(env.velocity) == "function" and env.velocity() or nil
    local await_vertical = type(env.await_vertical) == "function" and env.await_vertical or nil
    local status, reason = edges.step(holder.ml, env.now, character, env.player, velocity,
        await_vertical, world)
    if edge.kind == "portal" and holder.ml.phase == "press" then
        -- 出口可能就是下一扇门；切换指令、重新规划都不能提前再按上。
        state.portal_ready_at = holder.ml.pressed_at + (edge.reuse_delay or 0)
    end
    local rope = holder.ml.rope
    if type(rope) == "table" then
        state.on_rope, state.rope_index, state.rope_node = rope.active == true, rope.index, rope.node
    end
    if status == "running" then
        if state.params.avoid_damage and holder.ml.phase == "align" then state.walk_to = holder.ml.walk_to end
        return true
    end
    if status == "done" then
        release_move(env)
        event(env, "movement.edge_done", {
            task_id = state.task_id,
            kind = edge.kind,
            from = edge.from,
            to = edge.to,
            x = character.x,
            y = character.y,
            platform = character.platform,
            rope_active = state.on_rope == true and 1 or 0,
        })
        state.edge_attempts, state.edge_offset, state.interrupts = 0, 0, 0
        state.platform_changes = 0
        if state.edge_misses then state.edge_misses[edge_key(edge)] = nil end
        state.edge_index = state.edge_index + 1
        state.edge_state = nil
        if state.edge_index > #state.plan then
            if arrived(state, character, character.platform, state.goal_platform) then
                finish(state, env, "arrived")
                return false
            end
            local goal_x = params_goal_x(state)
            if state.goal_platform and character.platform == state.goal_platform and goal_x ~= nil then
                -- 最后一条边落在目标平台但离目标点还有距离：直接补一段终点走，
                -- 不把“路线已用完”当成一次失败重规划。
                return plan_walk(state, character, goal_x, env.now)
            end
            return replan(state, env, "plan_exhausted")
        end
        return true
    end
    release_move(env)
    if edge.kind == "portal" then
        -- 未确认落点不能证明传送未发生。只封本任务的这个方向，仍允许同平台对的普通边。
        local key = edge_key(edge)
        state.avoid[key] = math.huge
        event(env, "movement.edge_avoid", {
            task_id = state.task_id, key = key, kind = edge.kind, reason = reason, scope = "task",
        })
        state.edge_attempts, state.edge_offset, state.edge_state = 0, 0, nil
        replan(state, env, "portal_failed:" .. tostring(reason or "failed"))
        return false
    end
    if edge.kind:match("^rope") then
        local failure = tostring(reason or "failed")
        local attempts = state.edge_attempts or 0
        -- 源头平台都不对时，偏移重试不会变好；直接避开这条绳边。
        if edge.kind == "rope_grab" and character.on_ground == true and attempts < 2
            and failure:find("source_mismatch", 1, true) == nil then
            state.edge_attempts = attempts + 1
            state.edge_state = nil
            event(env, "movement.edge_retry", {
                task_id = state.task_id,
                kind = edge.kind,
                attempt = state.edge_attempts,
                reason = failure,
            })
            return true
        end
        local key = edge_key(edge)
        state.avoid[key] = env.now + AVOID_TTL
        event(env, "movement.edge_avoid", {
            task_id = state.task_id,
            key = key,
            kind = edge.kind,
            reason = failure,
            ttl = AVOID_TTL,
        })
        state.edge_attempts, state.edge_offset, state.edge_state = 0, 0, nil
        return replan(state, env, "rope_edge_failed:" .. failure)
    end
    local actual_platform = character.platform
    if actual_platform ~= nil and actual_platform ~= edge.from then
        -- 边失败时已经落到别的平台：先按现场重算，不把原来的边判死。
        state.edge_attempts, state.edge_offset, state.edge_state = 0, 0, nil
        state.platform_changes = (state.platform_changes or 0) + 1
        local key = edge_key(edge)
        state.edge_misses = state.edge_misses or {}
        state.edge_misses[key] = (state.edge_misses[key] or 0) + 1
        if state.platform_changes >= 3 or state.edge_misses[key] >= 2 then
            local key = edge_key(edge)
            state.avoid[key] = env.now + AVOID_TTL
            event(env, "movement.edge_avoid", {
                task_id = state.task_id,
                key = key,
                kind = edge.kind,
                reason = "actual_platform_changed",
                ttl = AVOID_TTL,
            })
            state.platform_changes = 0
            return replan(state, env, "edge_avoided:actual_platform_changed")
        end
        if character.on_ground ~= true then
            release_move(env)
            state.plan, state.edge_index, state.edge_state = nil, nil, nil
            publish_state(state, env, "waiting_observation", "character_airborne")
            return true
        end
        return replan(state, env, "actual_platform_changed")
    end
    local failure_reason = tostring(reason or "failed")
    if state.params.hunt and edge.kind == "downjump" and failure_reason == "downjump_unavailable"
        and character.on_ground == true and state.edge_attempts == 0 then
        -- 刚施法结束时原版可能未起跳。确认全程没有离地后只重试一次，不能重复发射已起跳动作。
        state.edge_attempts, state.edge_state = 1, nil
        event(env, "movement.edge_retry", {task_id = state.task_id, kind = edge.kind, attempt = 1, reason = failure_reason})
        return true
    end
    if NON_RETRYABLE_FAILURES[failure_reason] then
        local key = edge_key(edge)
        if state.params.hunt and edge.kind == "downjump" then
            -- 下跳不可用时仍可尝试从平台边缘走落。
            key = string.format("%d:%d:downjump", edge.from, edge.to)
        end
        state.avoid[key] = env.now + AVOID_TTL
        event(env, "movement.edge_avoid", {
            task_id = state.task_id,
            key = key,
            kind = edge.kind,
            reason = failure_reason,
            ttl = AVOID_TTL,
        })
        state.edge_attempts, state.edge_offset, state.edge_state = 0, 0, nil
        return replan(state, env, "edge_avoided:" .. failure_reason)
    end
    local attempts = (state.edge_attempts or 0) + 1
    event(env, "movement.edge_failed", {
        task_id = state.task_id,
        kind = edge.kind,
        from = edge.from,
        to = edge.to,
        reason = tostring(reason or "failed"),
        attempt = attempts,
    })
    if attempts <= #EDGE_RETRY_OFFSETS then
        state.edge_attempts = attempts
        state.edge_offset = EDGE_RETRY_OFFSETS[attempts]
        state.edge_state = nil
        event(env, "movement.edge_retry", {
            task_id = state.task_id,
            kind = edge.kind,
            offset = state.edge_offset,
            attempt = attempts,
        })
        return true
    end
    local key = edge_key(edge)
    state.avoid[key] = env.now + AVOID_TTL
    event(env, "movement.edge_avoid", {
        task_id = state.task_id,
        key = key,
        kind = edge.kind,
        reason = tostring(reason or "failed"),
        ttl = AVOID_TTL,
    })
    state.edge_attempts, state.edge_offset, state.edge_state = 0, 0, nil
    return replan(state, env, "edge_avoided:" .. tostring(reason))
end

local function edge_step(state, env, world, character, graph)
    local plan = state.plan
    local edge = plan and plan[state.edge_index]
    if not edge then return replan(state, env, "plan_exhausted") end
    if edge.kind ~= "walk" and edge.kind ~= "step" then
        return m2_edge_step(state, env, world, character, graph, edge)
    end
    if character.on_ground ~= true then
        -- 角色还在空中时不能按行走边推进；先松键等落地，落地后再重规划。
        release_move(env)
        state.plan, state.edge_index, state.edge_state = nil, nil, nil
        publish_state(state, env, "waiting_observation", "character_airborne")
        return true
    end
    if character.platform ~= edge.from then
        -- 实际平台与当前边起点不符：先按实际位置重规划，不把这条边判死。
        return replan(state, env, "platform_changed")
    end
    local destination = edge.destination
    if type(destination) ~= "number" then destination = params_goal_x(state) end
    if type(destination) ~= "number" then return replan(state, env, "destination_missing") end
    local delta = destination - character.x
    local tolerance = state.edge_index == #plan and state.params.tolerance or EDGE_TOLERANCE
    local edge_state = state.edge_state or {started_at = env.now, last_x = character.x, no_progress = 0}
    state.edge_state = edge_state
    if math.abs(delta) <= tolerance and (state.edge_index < #plan or band.inside(state.assignment, character.x)) then
        release_move(env)
        if state.edge_index < #plan then
            state.edge_index = state.edge_index + 1
            state.edge_attempts, state.edge_offset = 0, 0
            state.edge_state = {started_at = env.now, last_x = character.x, no_progress = 0}
            return true
        end
        if arrived(state, character, character.platform, state.goal_platform) then
            finish(state, env, "arrived")
            return false
        end
        return replan(state, env, "edge_done_not_arrived")
    end
    local api = player(env)
    if not api then return false end
    local direction = delta > 0 and "right" or "left"
    local ok, reason = api.move(direction)
    if not ok then return replan(state, env, reason or "move_rejected") end
    if state.params.avoid_damage then
        state.walk_to = destination
        -- 已向本段终点走过两个容差，下一处停顿不再算同一位置反复失败。
        if state.retry_x and math.abs(state.retry_x - destination) - math.abs(delta) >= 2 * EDGE_TOLERANCE then
            state.attempts, state.retry_x = 0, nil
        end
    end
    if math.abs(character.x - edge_state.last_x) < 1 then
        if state.params.avoid_damage and character.action_idle == false
            and (edge_state.busy_ticks or 0) < ACTION_GRACE_TICKS then
            edge_state.busy_ticks = (edge_state.busy_ticks or 0) + 1
        else
            edge_state.no_progress = edge_state.no_progress + 1
        end
    else
        edge_state.last_x, edge_state.no_progress, edge_state.busy_ticks = character.x, 0, 0
    end
    if edge_state.no_progress >= NO_PROGRESS_TICKS then
        state.walk_to = nil
        state.retry_x = character.x
        state.attempts = state.attempts + 1
        if state.attempts >= MAX_ATTEMPTS then
            finish(state, env, "blocked", "no_progress")
            return false
        end
        release_move(env)
        return replan(state, env, "no_progress")
    end
    return true
end

local function matching_combat(state, combat)
    return combat and combat.goal_id == state.params.goal_id and (not state.params.hunt
        or (combat.request_id == state.params.request_id and combat.hunt_version == state.applied_version
            and combat.scope_seq == (state.assignment and state.assignment.scope_seq)
            and combat.map_id == state.task_map_id and combat.scene_generation == state.graph_generation
            and (not state.combat_id or combat.task_id == state.combat_id)))
end

-- 仅接受 Hunt 本轮交战任务的单调行动号。拒绝也会消耗该号，旧事实不会再次按跳。
local function combat_jump(state, env, world, graph, request)
    local c, jump = world.character, state.jump
    local id = request and request.phase == "jump_throw" and request.jump_id
    if not jump and not (finite(id) and id > 0 and id % 1 == 0 and state.combat_id) then return false end
    local reason
    if jump and (id ~= state.jump_id or request.target_id ~= jump.target_id) then
        reason = "jump_interrupted"
    elseif not jump and state.jump_id and id <= state.jump_id then
        publish_state(state, env, "holding", state.jump_reason)
        return true
    else
        local target
        for _, mob in ipairs(world.mobs or {}) do
            if mob.object_id == request.target_id then target = mob; break end
        end
        if state.assignment and (not band.inside(state.assignment, c.x)
            or not band.target(state.assignment, target and target.x, state.target_scope)) then target = nil end
        local facing = env.facing()
        if jump then
            if c.on_ground and jump.airborne then
                reason = "jump_landed"
            elseif c.on_ground == nil or c.on_rope ~= false or not c.hp or c.hp < jump.hp
                or world.monsters_complete ~= true or not target or target.active == false
                or facing ~= jump.direction or math.abs(c.x - jump.x) > 1 then
                reason = "jump_interrupted"
            elseif env.now - jump.at >= 0.35 then
                -- 沿用已验证原地跳的离地期限；即使攻击端失联也不能跨过上升期保持跳键。
                reason = "jump_timeout"
            elseif not c.on_ground then
                jump.airborne = true
            end
        else
            state.jump_id, state.jump_reason = id, nil
            local edge = state.plan and state.plan[state.edge_index]
            release_owned(env)
            state.plan, state.edge_index, state.edge_state = nil, nil, nil
            state.params.x, state.params.y = nil, nil
            if request.skill_id ~= 4001344 or not request.jump_far_x or (edge and edge.kind ~= "walk")
                or request.jump_x ~= c.x or request.jump_y ~= c.y or request.jump_hp ~= c.hp
                or request.jump_direction ~= facing or not jump_throw.grounded(graph, c, target, world, facing) then
                reason = "jump_rejected"
            elseif not env.player.jump() then
                reason = "jump_rejected"
            else
                state.jump = {target_id = request.target_id, at = env.now, x = c.x, hp = c.hp, direction = facing}
                event(env, "movement.jump_throw", {task_id = state.task_id, jump_id = id, target_id = request.target_id,
                    platform = c.platform, x = c.x, y = c.y})
            end
        end
    end
    if reason then
        if jump then env.player.jump(false) end
        state.jump, state.jump_reason = nil, reason
    end
    publish_state(state, env, reason and "holding" or "jump_throw", reason)
    return true
end

-- 只有投射技的原版判定要求站稳。短暂松开方向，不回头、不等击杀；
-- 同一个位置不能反复请求刹停，事实失效或更换路段则立即恢复原行走。
local function escort_walk(state, env, character)
    local x = state.walk_to
    local edge = state.plan and state.plan[state.edge_index]
    if not x or not edge or not character.on_ground or state.on_rope then
        state.walk_to, state.brake = nil, nil
        return
    end
    -- 跨平台动作前留出最后一段路给对齐、助跑和起跳。
    local final = edge.kind == "walk" and state.edge_index == #state.plan
    if math.abs(x - character.x) <= (final and state.params.tolerance or SETTLE_REARM) then
        state.walk_to, state.brake = nil, nil
        return
    end
    local fact = env.read(protocol.state_topic("combat"))
    local combat = fact and fact.value
    if not matching_combat(state, combat) or combat.request_id ~= state.params.request_id
        or combat.scene_generation ~= state.graph_generation or combat.brake_to ~= x
        or combat.reason ~= "projectile_stance_settling" then
        state.brake = nil
        return
    end
    if not state.brake and (not state.last_brake_x or math.abs(character.x - state.last_brake_x) >= SETTLE_REARM) then
        state.brake = {until_time = env.now + SETTLE_SECONDS, edge = edge}
        state.last_brake_x = character.x
    end
    if state.brake and state.brake.edge == edge and env.now < state.brake.until_time then release_move(env) end
end

local function apply_hunt(state, env, task, world, portal)
    local order, reason, assignment = hunt_order.read(state, task, world, env)
    local params = state.params
    local version = order and order.version
    local idle = not order or order.phase == "wait" or order.phase == "paused"
    -- 认领分区与普通暂停不同：不新开一段，也不在半空丢掉正在执行的边。
    local changing = reason == "coord_scope_changed" or order and order.reason == "coord_hold"
    local must_finish = portal and portal.pressed_at or not portal and (not idle or changing) and committed(state)
    if version ~= state.applied_version and must_finish then
        -- 指挥与执行的观察可相差一拍。只完成手上这一段，下拍重读最新指令。
        state.finishing_edge = true
        return true
    end
    state.assignment, state.target_scope = assignment, order and order.target_scope
    if version ~= state.applied_version then
        if state.jump then state.jump, state.jump_reason = nil, "jump_interrupted" end
        if not idle then release_owned(env) end
        state.applied_version, state.blocked_reason, state.target_id = version, nil, nil
        state.plan, state.edge_index, state.edge_state = nil, nil, nil
        state.walk_to, state.brake, state.last_brake_x, state.retry_x = nil, nil, nil, nil
        state.attempts, state.replans, state.platform_changes, state.edge_misses = 0, 0, 0, {}
        state.edge_attempts, state.edge_offset, state.interrupts = 0, 0, 0
        state.last_hp, state.airborne_since = nil, nil
        params.goal_kind, params.x, params.y = "point", nil, nil
        params.position_topic, params.avoid_damage, params.leave_rope = nil, false, false
        if not idle then
            state.combat_id = order.combat_id
            if order.phase == "fight" then
                params.position_topic = protocol.state_topic("combat")
            else
                params.x, params.y = order.x, order.y
                params.avoid_damage = not order.coord_entry and task.avoid_damage ~= false
                params.leave_rope = order.phase == "scout" and order.leave_rope
            end
        end
    end
    if idle then
        release_owned(env)
        publish_state(state, env, order and order.phase or "waiting_directive", order and order.reason or reason)
        return false
    end
    if state.blocked_reason then
        publish_state(state, env, "blocked", state.blocked_reason)
        return false
    end
    if params.leave_rope and state.grounded then
        finish(state, env, "arrived")
        return false
    end
    return true
end

local function airborne_timeout(state, env)
    state.airborne_since = state.airborne_since or env.now
    if env.now - state.airborne_since <= 10 then return false end
    finish(state, env, "blocked", "airborne_timeout")
    return true
end

local function tick(state, env)
    state.walk_to = nil
    state.grounded, state.finishing_edge = false, false
    local task = read_task(env)
    local control = read_control(env)
    if control and control.action == "cancel" and state.task_id and control.task_id == state.task_id then
        finish(state, env, "cancelled", "goal_cancelled")
        return true
    end
    if state.finishing then
        local pending = state.finishing
        if pending.status == "arrived" then
            local world = env.observe()
            if not world or not world.ready or world.map_id ~= state.crossing.to then
                pending.status, pending.reason = "failed", "portal_result_unconfirmed"
            end
        end
        finish(state, env, pending.status, pending.reason)
        return true
    end
    if control and control.action == "pause" and state.task_id and control.task_id == state.task_id then
        return wait_for_input(state, env, "paused", "control_pause")
    end
    if task then
        if task.value.goal_kind == "crossing" and control and control.action == "cancel"
            and control.task_id == task.value.task_id then
            if state.task_id then finish(state, env, "cancelled", "superseded") end
            return true
        end
        if state.finished_task_id and task.value.task_id == state.finished_task_id then
            -- 调度会话已停止发布前，旧的共享事实最多还会存活一个 TTL；终态后不得重放。
            release_move(env)
            return true
        end
        if task.value.task_id ~= state.task_id then
            if state.crossing then
                finish(state, env, "cancelled", "superseded")
                return true
            end
            accept_task(state, task.value, env)
        end
        if control and control.action == "cancel" and control.task_id == state.task_id then
            finish(state, env, "cancelled", "goal_cancelled")
            return true
        end
        state.task_missing_since = nil
    elseif state.task_id then
        state.task_missing_since = state.task_missing_since or env.now
        if env.now - state.task_missing_since > TASK_LOST_MS / 1000 then
            finish(state, env, "cancelled", "task_lost")
            return true
        end
        return wait_for_input(state, env, "waiting_task", "task_missing")
    else
        return true
    end
    if not state.task_id then return true end
    local world = env.observe()
    local leg = state.crossing
    if leg then
        local status, reason = crossing.observe(leg, env, world, state.started_at)
        if status == "waiting_portal" then
            publish_state(state, env, status)
            return true
        elseif status then
            finish(state, env, status, reason)
            return true
        end
    end
    if type(world) ~= "table" or not world.ready or not world.character or not world.map_id
        or type(world.scene_generation) ~= "number" then
        return wait_for_input(state, env, "waiting_observation", "world_unavailable")
    end
    local scene = env.scene()
    if type(scene) ~= "table" or not scene.terrain or scene.terrain.status ~= "available" then
        return wait_for_input(state, env, "waiting_observation", "terrain_unavailable")
    end
    if state.task_map_id == nil then
        state.task_map_id = world.map_id
    elseif world.map_id ~= state.task_map_id then
        finish(state, env, "failed", "map_changed")
        return true
    end
    local ml = state.edge_state and state.edge_state.ml
    local portal = ml and ml.edge.kind == "portal" and ml
    if (task.value.scene_generation and task.value.scene_generation ~= world.scene_generation)
        or (portal and state.graph_generation ~= world.scene_generation) then
        -- 不能让重建地形清掉待确认的门，继而在新场景重按。
        finish(state, env, "failed", "scene_changed")
        return true
    end
    -- 统计相邻 HP 样本的下降，含空中等待；不把自然回复抵扣为防御收益。
    local hp = world.character.hp
    if hp then state.hp_loss = (state.hp_loss or 0) + math.max(0, (state.previous_hp or hp) - hp) end
    state.previous_hp = hp
    local graph, graph_reason = ensure_graph(state, world, scene)
    if not graph then
        return wait_for_input(state, env, "waiting_observation", graph_reason)
    end
    local character = world.character
    local params = state.params
    if character.hp ~= nil and character.hp <= 0 then
        finish(state, env, params.hunt and "unsafe" or "blocked", "character_dead")
        return true
    end
    local floor = params.hunt and (task.value.hp_floor or 0.3)
    if floor and floor > 0 and character.hp and character.max_hp and character.max_hp > 0
        and character.hp / character.max_hp <= floor then
        finish(state, env, "unsafe", "hp_floor")
        return true
    end
    character.platform = terrain.platform_at(graph, character.x, character.y, graph.model.stand_height)
    -- 位置状态互斥：地面优先，其次绳，最后空中；绳在平台端点附近时
    -- 不能因为几何距离把已落地角色误判成绳上。
    if character.on_ground == true then
        state.on_rope, state.rope_index = false, nil
    else
        local rope = rope_at(graph, character)
        if character.on_rope == true or (rope and not params.hunt) then
            state.on_rope, state.rope_index = true, rope and rope.index or state.rope_index
        else
            state.on_rope = false
        end
    end
    local portal_pending = portal and portal.pressed_at
    -- 跨图门户已在上面观察；同图门户按下后也只能先核实结果。其余未完成的
    -- 接近动作交回维护模块，结束的是当前步行子段，不是父目标。
    if params.maintenance and env.dialog_open and not portal_pending then
        finish(state, env, "blocked", "dialog_open")
        return true
    end
    if params.hunt or portal_pending then
        cleanup_avoid(state, env.now) -- 等待刷新期间也要让临时禁边按时过期。
        state.x, state.y, state.platform = character.x, character.y, character.platform
        state.grounded = character.on_ground == true and character.platform ~= nil
        if params.hunt and not apply_hunt(state, env, task.value, world, portal) then return true end
        -- 下落边可能一直等不到接地样本，沿用无路线时的滞空上限，避免指挥永久等候。
        if character.on_ground or state.on_rope then
            state.airborne_since = nil
        elseif not portal_pending and state.plan and airborne_timeout(state, env) then
            return true
        end
        -- 门触发后，即使仍在地面也必须先放键、核对落点，不能被受击或到达判断抢先重算。
        -- 触发前仍按普通行走处理中断。其他狩猎跨平台动作沿用边自身的落点判定。
        if portal_pending or not portal and committed(state) then
            state.last_hp = character.hp
            if edge_step(state, env, world, character, graph) then publish_state(state, env, "executing") end
            return true
        end
    end
    if params.position_topic then
        local fact = env.read(params.position_topic)
        local desired = fact and fact.value
        if not matching_combat(state, desired) then desired = nil end
        if params.hunt then state.target_id = desired and desired.target_id end
        if params.hunt and combat_jump(state, env, world, graph, desired) then return true end
        if desired and desired.phase == "positioning" and not band.inside(state.assignment, desired.x) then
            finish(state, env, "blocked", "stance_outside_band")
            return true
        end
        if not desired or desired.phase ~= "positioning" then
            release_owned(env)
            params.x, params.y = nil, nil
            state.plan, state.edge_index, state.edge_state = nil, nil, nil
            state.x, state.y = character.x, character.y
            if desired and desired.phase == "engaged" then
                -- 已经到达能出手的站位；同一场战斗下一次走位不累计上一次的失败。
                state.attempts, state.replans = 0, 0
                state.edge_attempts, state.edge_offset, state.interrupts = 0, 0, 0
            end
            if desired and desired.phase == "need_facing"
                and (desired.reason == "left" or desired.reason == "right") and character.on_ground
                and env.facing() ~= desired.reason then
                player(env).move(desired.reason)
                publish_state(state, env, "turning", desired.reason)
            else
                publish_state(state, env, "holding", "awaiting_position")
            end
            return true
        end
        if not params.x or (character.on_ground and (math.abs(desired.x - params.x) > params.tolerance
            or math.abs(desired.y - params.y) > params.tolerance)) then
            -- 移动的怪物只改变最终站位；同一平台上的目标漂移不打断已开始的跨平台边。
            local destination = terrain.platform_at(graph, desired.x, desired.y, graph.model.stand_height)
            if state.plan and destination == state.goal_platform then
                local last = state.plan[#state.plan]
                if last.kind == "walk" then last.destination = desired.x end
            else
                state.plan, state.edge_index, state.edge_state = nil, nil, nil
            end
            params.x, params.y = desired.x, desired.y
        end
    end
    if state.on_rope then
        local edge = state.plan and state.plan[state.edge_index]
        if not edge and params.rope and character.on_rope and params.rope == state.rope_index then
            -- 停止后可能仍附着在目标绳上，直接爬到目标高度，不跳回有怪的地面。
            state.plan = {{kind = "rope_climb", from = 0, to = 0, rope_index = params.rope, x = params.x,
                destination = params.x, target_y = params.y, rise = params.y - character.y}}
            state.edge_index = 1
        elseif not edge or not tostring(edge.kind):match("^rope") then
            local ok, reason = leave_rope_plan(state, graph, character)
            if not ok then
                release_move(env)
                finish(state, env, "blocked", reason)
                return true
            end
            -- 绳上启动的探路没有地面目的地，只需按实际出口安全离绳。
            if params.leave_rope then
                local exit = state.plan[1]
                params.goal_kind, params.platform, params.x = "platform", exit.to, exit.destination
            end
            state.replans = state.replans + 1
            publish_state(state, env, "executing", "rope_recovery")
        end
    end
    if not state.plan and character.on_ground ~= true and state.on_rope ~= true then
        if airborne_timeout(state, env) then return true end
        release_move(env)
        publish_state(state, env, "waiting_observation", "character_airborne")
        return true
    end
    state.airborne_since = nil
    if not character.platform and state.on_rope == true then
        -- 绳上角色没有平台投影；继续执行 rope 边，不能因为等平台观察而丢掉绳状态。
        state.x, state.y = character.x, character.y
    elseif not character.platform then
        release_move(env)
        publish_state(state, env, "waiting_observation", "character_platform_unknown")
        return true
    else
        state.x, state.y, state.platform = character.x, character.y, character.platform
    end
    if not params.hunt then cleanup_avoid(state, env.now) end
    if type(character.hp) == "number" then
        if type(state.last_hp) == "number" and character.hp < state.last_hp then
            -- 受击/击退：不记作边失败；释放输入后从现场重算，重复中断才临时避让。
            release_move(env)
            local key = state.plan and state.edge_index and state.plan[state.edge_index]
                and edge_key(state.plan[state.edge_index]) or nil
            state.edge_state, state.edge_attempts, state.edge_offset = nil, 0, 0
            state.plan, state.edge_index = nil, nil
            state.interrupts = (state.interrupts or 0) + 1
            event(env, "movement.interrupt", {
                task_id = state.task_id,
                count = state.interrupts,
                x = character.x,
                y = character.y,
            })
            if key and state.interrupts >= MAX_INTERRUPTS then
                state.avoid[key] = env.now + AVOID_TTL
                state.interrupts = 0
                event(env, "movement.edge_avoid", {
                    task_id = state.task_id,
                    key = key,
                    reason = "interrupts",
                    ttl = AVOID_TTL,
                })
            end
        end
        state.last_hp = character.hp
    end
    local goal_platform, target_reason
    if leg then
        if not leg.generation then
            local stand, reason = crossing.prepare(leg, scene, world, graph)
            if not stand then
                finish(state, env, "blocked", reason)
                return true
            end
            params.x, params.platform = stand.x, stand.index
        end
        goal_platform = params.platform
    elseif not params.rope then
        goal_platform, target_reason = target_platform(graph, params)
        if not goal_platform then
            finish(state, env, "blocked", target_reason)
            return true
        end
    end
    state.goal_platform = goal_platform
    if state.params.goal_kind == "platform" and not state.params.x then
        -- 起点和终点同台时也必须在到达判断之前解析平台中心。
        local platform = graph.platforms[goal_platform]
        state.params.x = (platform.left + platform.right) / 2
    end
    if arrived(state, character, character.platform, goal_platform) then
        if leg then
            local ok, reason = crossing.activate(leg, env, scene, character)
            if not ok then
                finish(state, env, "blocked", reason)
            else
                publish_state(state, env, leg.sent_at and "waiting_portal" or "settling")
            end
            return true
        end
        finish(state, env, "arrived")
        return true
    end
    if leg then leg.settling = nil end
    if not state.plan then
        local planned, reason = plan_from(state, graph, character, goal_platform, env)
        if not planned then
            if tostring(reason or ""):match("^unsupported") then
                return replan(state, env, reason)
            end
            finish(state, env, "blocked", reason)
            return true
        end
        if reason == "planned" then publish_state(state, env, "executing", "plan") end
    end
    if not edge_step(state, env, world, character, graph) then return true end
    if state.params.avoid_damage then escort_walk(state, env, character) end
    publish_state(state, env, "executing")
    return true
end

function M.step(state, env)
    if type(state) ~= "table" or type(env) ~= "table" then return false, "invalid_context" end
    env.now = tonumber(env.now) or 0
    local ok, result = pcall(tick, state, env)
    if not ok then
        finish(state, env, "failed", "runtime_error")
        return false, tostring(result)
    end
    return true
end

return M
