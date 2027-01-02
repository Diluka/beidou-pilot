-- movement 执行体：同图定点、持续跟随，或接近并通过一个指定跨图门户。
--
-- 只持有 move 槽，只写移动输入；规划与重规划调用 lib.terrain 纯函数，
-- 执行体负责目标解析、执行位置、观测、偏差/失败恢复和终态上报。
-- 跨会话只通过 env.read/publish/event 读写扁平标量，不直接调用调度会话。
local protocol = require("lib.agent.protocol")
local hunt_order = require("lib.agent.hunt_order")
local band = require("lib.hunt.band")
local tactics = require("lib.combat.tactics")
local directive = require("lib.combat.directive")
local skills = require("lib.combat.skills")
local mob_filter = require("lib.combat.mob_filter")
local space = require("lib.combat.space")
local range = require("lib.hunt_range")
local terrain = require("lib.terrain")
local combat_jump = require("lib.movement.combat_jump")
local edges = require("lib.movement.edges")
local crossing = require("lib.movement.crossing")
local route = require("lib.movement.route")
local walk = require("lib.movement.walk")
local displacement = require("lib.movement.displacement")

local M = {}

local ARRIVAL_TOLERANCE = 12
local EDGE_TOLERANCE = 12
local NO_PROGRESS_TICKS = 20
-- 施法会锁住水平位移；最多额外容纳一秒的动作锁，持续卡住仍按原重试上限退出。
local ACTION_GRACE_TICKS = 30
local APPROACH_MARGIN = 72
local MAX_ATTEMPTS = 3
local MAX_REPLANS = 12
local PLAN_BATCH = 16
local TASK_LOST_MS = 2000
local STATE_INTERVAL = 0
local AVOID_TTL = 60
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

local function rope_exit(graph, rope, character)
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
    if not target then return nil end
    local platform = graph.platforms[target]
    local destination = math.max(platform.left + 8, math.min(platform.right - 8, rope.x))
    return {kind = "rope_leave", from = 0, to = target, x = rope.x, destination = destination,
        rise = target_y - character.y, rope_index = rope.index}
end

local function leave_rope_plan(state, graph, character)
    -- 资源编号与数组顺序无关。恢复要以本拍脚点重新认绳，不能复用暂停前的索引。
    local rope = rope_at(graph, character)
    if not rope then return false, "on_rope_unknown" end
    state.rope_index = rope.index
    local exit = rope_exit(graph, rope, character)
    if not exit then return false, "on_rope_no_exit" end
    state.plan = {exit}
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

-- 狩猎落在同图门入口时，对齐停稳期间仍可重选；按门后必须等落点确认。
local function committed(state)
    local ml = state.edge_state and state.edge_state.ml
    if ml and state.params.hunt and ml.edge.kind == "portal" then return ml.pressed_at ~= nil end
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
    if phase == "waiting_dialog" or state.params.goal_kind == "follow" or state.params.avoid_damage or state.params.hunt then
        value.goal_id, value.request_id = state.params.goal_id, state.params.request_id
        value.map_id, value.scene_generation = state.task_map_id, state.params.scene_generation or state.graph_generation
        value.target_id = state.params.target_id
        if phase == "executing" then value.walk_to = state.walk_to end
        if value.walk_to and (edge.kind == "jumpup" or edge.kind == "horizontal_jump") then
            value.landing_platform, value.landing_x = edge.to, edge.destination
        end
    end
    if state.params.hunt then
        value.hunt_version = state.hunt_order_version or 0
        if state.lease then
            value.scope_seq, value.coord_revision = state.lease.scope_seq, state.lease.revision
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
        if state.finishing_edge and phase ~= "stopped" and phase ~= "waiting_dialog" then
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
    local value = state_value(state, phase, reason)
    local d = state.displacement
    if phase == "displacing" and d then
        value.motion_skill, value.motion_ready, value.direction = d.skill_id, d.ready, d.direction
        value.launch_hp, value.floor_y, value.sample = d.hp, d.y, env.real_now
        value.motion_goal = d.goal_x
        value.speed, value.height = d.speed, d.height
    end
    publish(env, protocol.state_topic("movement"), value,
        (state.walk_to or d) and protocol.ESCORT_TTL_MS or protocol.STATE_TTL_MS)
end

-- 长期任务可能在跨平台动作中丢失指挥或观察，此时还要撤回本会话按住的跳跃。
local function wait_for_input(state, env, phase, reason)
    state.displacement = nil
    if state.jump then state.jump, state.jump_reason = nil, "jump_interrupted" end
    release_owned(env)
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
    local follow = task_id and state.params.goal_kind == "follow"
    if status == "arrived" and (follow or state.params.position_topic) then
        state.plan, state.edge_index, state.edge_state = nil, nil, nil
        if follow then
            state.last_jump = nil
            state.params.chasing = false
            state.attempts, state.replans, state.platform_changes = 0, 0, 0
            state.edge_attempts, state.edge_offset = 0, 0
        end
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
        if follow or state.params.avoid_damage or state.params.hunt then publish_state(state, env, "stopped", reason) end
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
        env.receipt = value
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
    state.displacement, state.quoted, state.motion = nil, nil, nil
    state.jump_id, state.jump_reason = nil, nil
    state.hunt_order_version, state.applied_version, state.blocked_reason, state.target_id = nil, nil, nil, nil
    state.lease, state.assignment, state.target_scope = nil, nil, nil
    state.params = {
        hunt = fact.hunt,
        maintenance = fact.maintenance,
        refuge = fact.request_kind == "idle" or fact.request_kind == "advance_refuge",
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
        auto_motion = fact.auto_motion,
        request_id = fact.request_id,
    }
    state.task_map_id = fact.map_id
    if fact.goal_kind == "follow" then
        state.params.target, state.params.target_id = fact.target, fact.target_id
        state.params.scene_generation = fact.scene_generation
        state.params.follow_distance, state.params.stop_distance = fact.follow_distance, fact.stop_distance
        state.params.tolerance = math.min(EDGE_TOLERANCE, fact.stop_distance)
    elseif fact.goal_kind == "crossing" then
        state.crossing = {from = fact.map_id, to = fact.target_map_id, name = fact.portal, x = fact.x, y = fact.y}
        state.params.tolerance = 6
    end
    state.walk_to = nil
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
    state.edge_attempts, state.edge_offset = 0, 0
    state.edge_misses = {}
    state.on_rope, state.rope_index, state.rope_node = false, nil, nil
    event(env, "movement.accept", {task_id = state.task_id, goal_kind = state.params.goal_kind})
    return true
end

local function read_task(env)
    local fact = env.read(protocol.task_topic("movement"))
    if type(fact) ~= "table" or type(fact.value) ~= "table" then return nil end
    local value = fact.value
    if value.executor ~= "movement" or type(value.task_id) ~= "string" then return nil end
    if not protocol.current_task(env, value, fact.session_id) then return nil end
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
    local graph, reason = route.build(scene.terrain, world.map_id, nil, {refuge = state.params.refuge})
    if not graph then return nil, reason or "terrain_invalid" end
    state.graph, state.graph_generation = graph, world.scene_generation
    state.plan, state.edge_index, state.edge_state = nil, nil, nil
    state.last_jump = nil
    state.avoid = {}
    for _, pair in ipairs(state.block_hints or {}) do state.avoid[pair] = math.huge end
    state.edge_attempts, state.edge_offset = 0, 0
    state.on_rope, state.rope_index, state.rope_node = false, nil, nil
    return graph
end

local function target_platform(graph, params)
    if params.goal_kind == "follow" then return params.platform end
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
    if params.goal_kind == "follow" then
        -- 进入保持距离后不追小幅走动；拉开才重新靠近。不同平台不能只按水平距离判定。
        local distance = params.chasing and params.stop_distance or params.follow_distance
        return character.on_ground == true and math.abs(character.x - params.x) <= distance
    end
    -- 台边的可站点可能偏离门心，进入步行容差时仍未进入激活窗。
    if state.crossing and not crossing.in_range(character, state.crossing) then return false end
    local goal_x = params_goal_x(state)
    if goal_x == nil then return false end
    return math.abs(character.x - goal_x) <= state.params.tolerance and character.on_ground ~= false
        and (state.params.leave_rope or band.standing(state.assignment, character))
end

local function plan_walk(state, character, goal_x, now)
    state.plan = {{kind = "walk", from = character.platform, to = character.platform, x = character.x,
        destination = goal_x}}
    state.edge_index, state.edge_state = 1, {started_at = now, last_x = character.x, no_progress = 0}
    return true, "planned"
end

local function plan_from(state, graph, character, goal_platform, env)
    local params = state.params
    local pending = params.pending
    params.pending = nil
    local goal_x = params_goal_x(state)
    if goal_x == nil then return false, "target_x_missing" end
    -- 跳上后补走时跌落会丢掉计划，不经过边失败重试。等实际落回起跳平台、
    -- 需要重新寻路时才避让；一次跌落、腾空或按计划折返都不封路。
    local last = state.last_jump
    if last and character.platform == last.from and last.count >= MAX_ATTEMPTS then
        state.avoid[last.key] = env.now + AVOID_TTL
        if state.params.goal_kind == "follow" then
            state.params.fall_avoid = state.params.fall_avoid or {}
            state.params.fall_avoid[last.key] = state.avoid[last.key]
        end
        event(env, "movement.edge_avoid", {
            task_id = state.task_id, key = last.key, kind = last.kind, reason = "repeated_fall", ttl = AVOID_TTL,
        })
        state.last_jump = nil
    end
    if goal_platform and character.platform == goal_platform then
        -- 调用方已核对到达；离终点很近但尚未过分界线时仍需继续走。
        -- 同平台也可能借两扇门绕经另一层回到远端。
        if #graph.shortcuts == 0 then
            return plan_walk(state, character, goal_x, env.now)
        end
    end
    local plan_options = {blocked = state.avoid, start_x = character.x, action_penalty = 0.75, current_attributes = true}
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
    local edges, reason, resume
    -- 收键后仍会滑行，同台坐标变化只影响步行耗时；起跳与按门仍由执行器按实位对齐。
    if pending then
        if pending.graph ~= graph or pending.from ~= character.platform or pending.to ~= goal_platform
            or pending.x ~= goal_x or pending.speed ~= plan_options.speed or pending.jump ~= plan_options.max_jump_height then
            return false, "planning_changed"
        end
        edges, reason, resume = pending.resume()
    else
        -- 门口和本图固定目的地都可能需要探索整张图。续算只属于本次任务，不跨换令。
        if not params.hunt and not params.position_topic and params.goal_kind ~= "follow" then
            plan_options.batch_size = PLAN_BATCH
        end
        edges, reason, resume = route.plan(graph, character.platform, goal_platform, plan_options)
    end
    if resume then
        params.pending = {graph=graph, from=character.platform, to=goal_platform, x=goal_x,
            speed=plan_options.speed, jump=plan_options.max_jump_height, resume=resume}
        return true, "planning"
    end
    if not edges then return false, reason or "no_path" end
    if #edges == 0 and character.platform == goal_platform then return plan_walk(state, character, goal_x, env.now) end
    if #edges == 0 then return false, "no_path" end
    for _, edge in ipairs(edges) do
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
    -- 只有平台跳跃使用同一步物理脚点；不改变战斗授权、绳梯或门户使用的角色坐标。
    local pose = character.physics
    if (edge.kind == "jumpup" or edge.kind == "horizontal_jump") and pose and pose.update_id
        and pose.x and pose.y and pose.on_ground == character.on_ground and not character.on_rope then
        character.x, character.y = pose.x, pose.y
        character.platform = terrain.platform_at(graph, pose.x, pose.y, 20)
        state.x, state.y, state.platform = pose.x, pose.y, character.platform
    end
    local holder = state.edge_state
    if not holder or not holder.ml then
        holder = {ml = edges.new(edge, graph, character, env.now, {
            offset = state.edge_offset or 0,
            miss = holder and holder.miss,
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
    local prior = holder.ml.flight
    local status, reason = edges.step(holder.ml, env.now, character, env.player, velocity,
        await_vertical, world)
    local launch = holder.ml.flight
    if launch and not prior then
        event(env, "movement.launch", {task_id = state.task_id, kind = edge.kind, mode = launch.mode,
            from = edge.from, to = edge.to, x = launch.x, y = launch.y, vx = velocity,
            aim = launch.aim, update = launch.update, attempt = (state.edge_attempts or 0) + 1})
    end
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
        -- 绳上的中间节点只是寻路刻度，不是停靠点。下一段仍在同一根绳就继续按方向。
        local following = state.plan[state.edge_index + 1]
        if character.on_rope and following and following.kind == "rope_climb" and following.rope_index == edge.rope_index then
            env.player.move(following.rise < 0 and "up" or "down")
        end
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
        state.edge_attempts, state.edge_offset = 0, 0
        state.platform_changes = 0
        -- 跌落时可能已经滑出很远，比较同一目标的起跳点和落台点，不比较回落点。
        if prior and not state.params.hunt and not state.params.position_topic then
            local last, key = state.last_jump, edge_key(edge)
            if last and last.key == key and math.abs(last.x - prior.x) <= EDGE_TOLERANCE
                and math.abs(last.landing - character.x) <= EDGE_TOLERANCE then
                last.count = last.count + 1
            else
                state.last_jump = {key = key, kind = edge.kind, from = edge.from, x = prior.x,
                    landing = character.x, count = 1}
            end
        else
            state.last_jump = nil
        end
        if state.edge_misses then state.edge_misses[edge_key(edge)] = nil end
        state.edge_index = state.edge_index + 1
        state.edge_state = nil
        if state.edge_index > #state.plan then
            if state.params.goal_kind == "follow" then
                -- 刚完成的跳跃、爬绳或过门可能已把目标留在另一层。下拍按实时位置决定下一步。
                state.plan, state.edge_index = nil, nil
                return true
            end
            -- 跨图的末跳即使正好落在门口，也要回到入口激活与换图确认流程。
            if not state.crossing and arrived(state, character, character.platform, state.goal_platform) then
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
        -- 上攀最后一段可能在两拍之间直接翻过绳顶。先按实际落点重定位，不能封掉已爬通的绳。
        local exit = edge.kind == "rope_climb" and state.plan[state.edge_index + 1] or edge
        if failure == "rope_mismatch" and exit and exit.kind == "rope_leave" and character.on_rope == false
            and character.platform == exit.to then
            return replan(state, env, "rope_exit_observed")
        end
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
    local jump = edge.kind == "jumpup" or edge.kind == "horizontal_jump"
    if attempts <= (jump and 2 or #EDGE_RETRY_OFFSETS) then
        state.edge_attempts = attempts
        state.edge_offset = EDGE_RETRY_OFFSETS[attempts]
        -- 反馈仅属于本次计划的当前边，换图、改道或落到其他平台均随边状态丢弃。
        local miss = holder.ml.miss
        state.edge_state = miss and {miss = miss} or nil
        event(env, "movement.edge_retry", {
            task_id = state.task_id,
            kind = edge.kind,
            offset = state.edge_offset,
            launch_x = miss and miss.x,
            travel = miss and miss.travel,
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
    local api = player(env)
    if not api then return false end
    -- 跨图末段由本拍入口在进窗后停车、按门和核实落点，不在步行边上提前结束。
    local can_stop = state.edge_index < #plan
        or not state.crossing and math.abs(delta) <= tolerance and band.standing(state.assignment, character)
    local aligned, reason = walk.approach(api, character, destination, tolerance, false, can_stop)
    if reason then return replan(state, env, reason) end
    if aligned then
        if state.edge_index < #plan then
            if edge.from ~= edge.to then state.last_jump = nil end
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
    if state.params.avoid_damage then
        state.walk_to = destination
        -- 已向本段终点走过两个容差，下一处停顿不再算同一位置反复失败。
        if state.retry_x and math.abs(state.retry_x - destination) - math.abs(delta) >= 2 * EDGE_TOLERANCE then
            state.attempts, state.retry_x = 0, nil
        end
    end
    if math.abs(character.x - edge_state.last_x) < 1 then
        if (state.params.avoid_damage or state.params.hunt) and character.action_idle == false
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
            and combat.scope_seq == (state.lease and state.lease.scope_seq)
            and combat.map_id == state.task_map_id and combat.scene_generation == state.graph_generation
            and (not state.combat_id or combat.task_id == state.combat_id)))
end

-- 归属已由 matching_combat 核对；即使请求消失，已持有的跳键仍须由原执行体收回。
local function hunt_jump(state, env, world, graph, request)
    if not state.jump and (not state.combat_id or not request or request.phase ~= "jump_throw") then return false end
    local handled, phase, reason = combat_jump.step(state, {
        player = env.player, now = env.now, facing = env.facing,
        event = function(topic, value) event(env, topic, value) end,
        accept_target = function(target)
            return not state.assignment or (band.standing(state.assignment, world.character)
                and band.target(state.assignment, target, state.target_scope))
        end,
        prepare_jump = function()
            local edge = state.plan and state.plan[state.edge_index]
            release_owned(env)
            state.plan, state.edge_index, state.edge_state = nil, nil, nil
            state.params.x, state.params.y = nil, nil
            return not edge or edge.kind == "walk"
        end,
    }, world, graph, request)
    if handled then publish_state(state, env, phase, reason) end
    return handled
end

-- 只报告可顺手攻击的行走段。出手时的停步和恢复由原版处理，方向意图保持不变。
local function escort_walk(state, character)
    local x = state.walk_to
    local edge = state.plan and state.plan[state.edge_index]
    if not x or not edge or not character.on_ground or state.on_rope then
        state.walk_to = nil
        return
    end
    -- 跨平台动作前留出最后一段路给对齐、助跑和起跳。
    local final = edge.kind == "walk" and state.edge_index == #state.plan
    if math.abs(x - character.x) <= (final and state.params.tolerance or APPROACH_MARGIN) then
        state.walk_to = nil
    end
end

-- 同区重选只要求离绳时，已在执行的同绳动作可直接用于这个目的。
-- 只保留到第一处离绳，不能把旧路线后续的走、跳、过门算作入区动作。
local function climbing_exit(state, rope)
    for i = state.edge_index, #state.plan do
        local edge = state.plan[i]
        if edge.rope_index ~= rope.index then return end
        if edge.kind == "rope_leave" then return i end
        if edge.kind ~= "rope_climb" then return end
    end
end

local function apply_hunt(state, env, task, world, portal)
    local order, reason, assignment, lease = hunt_order.read(state, task, world, env)
    local params = state.params
    local version = order and order.version
    local idle = not order or order.phase == "wait" or order.phase == "paused"
    -- 认领分区与普通暂停不同：不新开一段，也不在半空丢掉正在执行的边。
    local changing = reason == "coord_scope_changed" or order and order.reason == "coord_hold"
    local must_finish = portal and portal.pressed_at or not portal and (not idle or changing) and committed(state)
    local exit_index
    if version ~= state.applied_version and must_finish then
        -- 必须看本拍附着与当前绳轴，不能用上次的 rope_index 或附近的绳推测。
        local c = world.character
        local edge = state.plan and state.plan[state.edge_index]
        local rope = assignment and edge and edge.kind == "rope_climb" and c.on_rope == true and c.on_ground == false
            and rope_at(state.graph, c)
        if rope and assignment.phase == "active" and state.assignment and state.assignment.scope_seq == order.scope_seq
            and order.phase == "scout" and order.coord_entry and order.leave_rope then
            exit_index = climbing_exit(state, rope)
        end
        if exit_index then
            event(env, "movement.rope_entry", {task_id = state.task_id, scope_seq = order.scope_seq,
                version = version, rope_index = rope.index, x = c.x, y = c.y, platform = state.plan[exit_index].to})
        elseif rope and rope.index == edge.rope_index and order.reason == "coord_hold" and assignment.phase == "hold"
            and rope_exit(state.graph, rope, c) then
            event(env, "movement.rope_hold", {task_id = state.task_id, scope_seq = order.scope_seq,
                version = version, rope_index = rope.index, x = c.x, y = c.y})
        else
            state.finishing_edge = true
            return true
        end
    end
    state.lease, state.assignment, state.target_scope = lease, assignment, order and order.target_scope
    if version ~= state.applied_version then
        if state.jump then state.jump, state.jump_reason = nil, "jump_interrupted" end
        if not idle and not exit_index then release_owned(env) end
        state.applied_version, state.blocked_reason, state.target_id = version, nil, nil
        if exit_index then
            for i = #state.plan, exit_index + 1, -1 do state.plan[i] = nil end
            state.goal_platform = state.plan[exit_index].to
        else
            state.plan, state.edge_index, state.edge_state = nil, nil, nil
        end
        state.walk_to, state.retry_x = nil, nil
        state.attempts, state.replans, state.platform_changes, state.edge_misses = 0, 0, 0, {}
        state.edge_attempts, state.edge_offset = 0, 0
        state.airborne_since = nil
        params.goal_kind, params.x, params.y = "point", nil, nil
        params.position_topic, params.avoid_damage, params.leave_rope = nil, false, false
        if not idle then
            state.combat_id = order.combat_id
            params.avoid_damage = not order.coord_entry and task.avoid_damage ~= false
            if order.phase == "fight" then
                params.position_topic = protocol.state_topic("combat")
            else
                params.x, params.y = order.x, order.y
                params.leave_rope = order.phase == "scout" and order.leave_rope
                if exit_index then
                    local exit = state.plan[exit_index]
                    params.goal_kind, params.platform, params.x = "platform", exit.to, exit.destination
                end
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
    return true, order
end

-- 连续慢拍下，移动先于战斗运行，每次拿到的都是新版，上一轮的战斗回报已经过期。
-- 从本拍重新核实转向或同台短移。不能拿过期站位追怪，也不代替战斗判断出手或起跳。
local function rescan_position(state, env, task, world, order)
    local c, facing = world.character, env.facing()
    if not state.grounded or c.on_rope or state.jump or not c.hp or not c.max_hp or c.max_hp <= 0
        or not world.monsters_complete or not world.mobs or facing ~= "left" and facing ~= "right"
        or order.coord_entry or not band.standing(state.assignment, c) then return end
    for _, status in ipairs(env.character and env.character.buffs or {}) do
        if status.stat == "STUN" or status.stat == "SEAL" or status.stat == "MONSTER_RIDING" then return end
    end
    local types, reason = mob_filter.parse(task.mob_ids)
    if reason then return end
    local loadout = skills.loadout(c, world.inventory_info, task)
    if not loadout then return end
    local graph, a, area = state.graph, state.assignment, loadout.area
    local shot = loadout.single or area
    -- 与战斗一致：自由狩猎允许原版替选，不能为避开窗口外的另一只怪反而穿怪。
    if not a and shot.effects[1].geometry.melee_guard then shot.free_aim = true end
    local list, direct_only = directive.hunt_candidates(order, world, graph, shot, env, types, a)
    local area_dir
    if area then
        local group = area == shot and list or directive.hunt_candidates(order, world, graph, area, env, types, a)
        local _, count, dir = space.coverage(area, group, c, facing, types and world.mobs, a, order.target_scope)
        if count >= 2 then return nil, dir end
        area_dir = dir
    end
    local technique, contact, contact_dir = tactics(state, c.job)
    if technique and technique.contact then contact, contact_dir = technique.contact(graph, world, shot, facing) end
    directive.interchangeable(shot, list)
    local turn, target, distance
    for _, mob in ipairs(list) do
        if not order.focus_object_id or order.focus_object_id == mob.object_id then
            if mob == contact then return nil, contact_dir end
            local status, _, direction = env.aim(shot, c, mob, facing, env.attack_terrain(), world)
            if status == "inside" then
                if direction == facing then return end
                turn = direction
            -- 步行中可能只有部分动作框够到，仍需走到全覆盖站位；弹道未知或受阻不据此移动。
            elseif (status == "outside" or status == "variable") and not direct_only and not mob.can_fly
                and c.platform == order.platform then
                local d = (c.x - mob.x)^2 + (c.y - mob.y)^2
                if not target or d < distance or d == distance and mob.object_id < target.object_id then
                    target, distance = mob, d
                end
            end
        end
    end
    if turn or area_dir then return nil, turn or area_dir end
    if not target then return end
    local platform = graph.platforms[c.platform]
    local room = space.room(world, platform, shot, target, c.x)
    local point = range.approach(shot, c, target, platform, world, nil, nil, band.room(a, room))
    if point and terrain.platform_at(graph, point.x, point.y, graph.model.stand_height) == c.platform then
        return {phase = "positioning", x = point.x, y = point.y, target_id = target.object_id}
    end
end

local function apply_follow(state, env, graph, portal)
    local params, target = state.params
    for _, other in ipairs(env.players() or {}) do
        if other.character_id == params.target_id and other.name == params.target then
            target = other
            break
        end
    end
    local visible = target and finite(target.x) and finite(target.y)
    -- 即使正在跨台，也不能把目标失联或挪位前的回落算到新站位。保留其他原因的避让。
    if not visible or target.x ~= params.x or target.y ~= params.y then
        state.last_jump = nil
        if params.fall_avoid then
            for key, expiry in pairs(params.fall_avoid) do
                if state.avoid[key] == expiry then state.avoid[key] = nil end
            end
            params.fall_avoid = nil
        end
    end
    -- 已承诺的跨台边先落脚。丢人时立即放键；按下的门由外层继续核实，不能重按。
    if visible and not portal and committed(state) then return true end
    local destination = visible and terrain.platform_at(graph, target.x, target.y, EDGE_TOLERANCE)
    if not destination or destination ~= params.platform then
        state.plan, state.edge_index, state.edge_state = nil, nil, nil
        state.edge_attempts, state.edge_offset = 0, 0
        params.platform, params.x, params.y = destination, nil, nil
        if not destination then
            -- 远端没有可靠的接地标记。跳起时没有近脚下平台，等落地再规划，不追旧点。
            wait_for_input(state, env, "waiting_observation", visible and "target_airborne" or "target_unavailable")
            return false
        end
    end
    params.x, params.y = target.x, target.y
    local last = state.plan and state.plan[#state.plan]
    if last and last.kind == "walk" and last.from == last.to then last.destination = target.x end
    return true
end

local function airborne_timeout(state, env)
    state.airborne_since = state.airborne_since or env.now
    if env.now - state.airborne_since <= 10 then return false end
    finish(state, env, "blocked", "airborne_timeout")
    return true
end

local function tick(state, env, task)
    local previous_walk = state.walk_to
    state.walk_to = nil
    state.grounded, state.finishing_edge = false, false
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
        if status == "waiting_observation" then
            return wait_for_input(state, env, status, reason)
        elseif status then
            finish(state, env, status, reason)
            return true
        end
        if leg.releasing then
            if env.now - leg.sent_at < 0.2 then
                publish_state(state, env, "waiting_portal")
                return true
            end
            if not crossing.released(env.player) then
                return wait_for_input(state, env, "waiting_portal")
            end
            leg.releasing = nil
        end
    end
    if type(world) ~= "table" or not world.ready or not world.character or not world.map_id
        or type(world.scene_generation) ~= "number" then
        return wait_for_input(state, env, "waiting_observation", "world_unavailable")
    end
    if task.value.hunt and task.value.map_id == world.map_id and task.value.scene_generation == world.scene_generation then
        protocol.ack(env, task.value)
    end
    local scene = env.scene()
    if type(scene) ~= "table" or not scene.terrain or scene.terrain.status ~= "available" then
        return wait_for_input(state, env, "waiting_observation", "terrain_unavailable")
    end
    if leg and (scene.map_id ~= leg.from or scene.scene_generation ~= world.scene_generation) then
        return wait_for_input(state, env, "waiting_observation", "portal_scene_mismatch")
    end
    if state.task_map_id == nil then
        state.task_map_id = world.map_id
    elseif world.map_id ~= state.task_map_id then
        finish(state, env, "failed", "map_changed")
        return true
    end
    local ml = state.edge_state and state.edge_state.ml
    local portal = ml and ml.edge.kind == "portal" and ml
    if task.value.hold_input and not (portal and portal.pressed_at) then
        return wait_for_input(state, env, "holding", "executor_recheck")
    end
    if (task.value.scene_generation and task.value.scene_generation ~= world.scene_generation)
        or (portal and state.graph_generation ~= world.scene_generation) then
        -- 不能让重建地形清掉待确认的门，继而在新场景重按。
        finish(state, env, "failed", "scene_changed")
        return true
    end
    -- 统计相邻 HP 样本的下降，含空中等待；不把自然回复抵扣为防御收益。
    local hp = world.character.hp
    local hurt = hp and state.previous_hp and hp < state.previous_hp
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
    character.platform = terrain.platform_at(graph, character.x, character.y, graph.model.stand_height)
    state.grounded = character.on_ground == true and character.platform ~= nil
    -- 位置状态互斥：地面优先，其次绳，最后空中；绳在平台端点附近时
    -- 不能因为几何距离把已落地角色误判成绳上。
    if character.on_ground == true then
        state.on_rope, state.rope_index = false, nil
    else
        local rope = rope_at(graph, character)
        if character.on_rope == true or (character.on_rope == nil and rope and not params.hunt) then
            state.on_rope, state.rope_index = true, rope and rope.index or state.rope_index
        else
            state.on_rope = false
        end
    end
    local portal_pending = portal and portal.pressed_at
    -- 导航跳抓时，接近顶点恰好会失去脚下平台投影；仍须由当前动作保持上键并确认挂绳。
    local follow = params.goal_kind == "follow"
    if state.displacement then
        local d = state.displacement
        state.x, state.y, state.platform = character.x, character.y, character.platform
        local fact = env.read(protocol.state_topic("combat"))
        local ack = fact and fact.value
        local authorized = matching_combat(state, ack) and ack.request_id == params.request_id
            and ack.motion_task == state.task_id and ack.motion_sample and ack.motion_sample <= env.real_now
            and env.real_now - ack.motion_sample <= 0.15 and displacement.clear(world, character.x, d.goal_x, d.y)
        local running, result = displacement.step(d, env, character, hurt or d.generation ~= world.scene_generation, authorized)
        if d.launch and not d.reported then
            event(env, "movement.quote", d)
            d.reported = true
        end
        if running then
            publish_state(state, env, "displacing")
            return true
        end
        event(env, "movement.landing", {task_id = state.task_id, reason = result, x = character.x, y = character.y,
            elapsed_ms = math.floor((env.now-d.start)*1000), mp = character.mp, platform = character.platform})
        state.displacement, state.plan = nil, nil
        release_owned(env)
        publish_state(state, env, "holding", result)
        return true
    end
    local order
    -- 普通跳跃越过缺口时也没有平台投影。起跳后由同一条边制动、松跳、确认落点。
    local jumping = ml and ml.flight ~= nil
    if params.hunt or follow or portal_pending or jumping or (ml and ml.phase == "grab_flight" and not character.on_rope) then
        cleanup_avoid(state, env.now) -- 等待刷新期间也要让临时禁边按时过期。
        state.x, state.y, state.platform = character.x, character.y, character.platform
        state.grounded = character.on_ground == true and character.platform ~= nil
        if params.hunt then
            local proceed, current = apply_hunt(state, env, task.value, world, portal)
            if not proceed then return true end
            order = current
        end
        if follow and not portal_pending and not apply_follow(state, env, graph, portal) then return true end
        -- 下落边可能一直等不到接地样本，沿用无路线时的滞空上限，避免指挥永久等候。
        if character.on_ground or state.on_rope then
            state.airborne_since = nil
        elseif not portal_pending and state.plan and airborne_timeout(state, env) then
            return true
        end
        -- 门触发后，即使仍在地面也必须先放键、核对落点，不能被受击或到达判断抢先重算。
        -- 触发前仍按普通行走处理中断。其他狩猎跨平台动作沿用边自身的落点判定。
        if portal_pending or not portal and committed(state) then
            if env.dialog_open and not portal_pending then return wait_for_input(state, env, "waiting_dialog", "dialog_open") end
            if edge_step(state, env, world, character, graph) then publish_state(state, env, "executing") end
            return true
        end
    end
    if params.position_topic then
        local fact = env.read(params.position_topic)
        local desired = fact and fact.value
        if not matching_combat(state, desired) then desired = nil end
        local turn
        if not desired and task.value.rescan and order and order.phase == "fight" and not order.turret then
            desired, turn = rescan_position(state, env, task.value, world, order)
        end
        -- 清障仅借用当前行走段，路线仍属于原主攻。正常提前接战只走完同目标最后一段。
        local target_id = desired and (desired.route_target_id or desired.target_id)
        if state.assignment and state.assignment.platforms and desired and target_id and target_id > 0 then
            -- 战斗反馈可能落后一拍。怪物已换层时不再沿旧站位追，等本轮战斗重新选怪。
            local allowed = false
            for _, mob in ipairs(world.mobs or {}) do
                if mob.object_id == target_id then
                    allowed = world.monsters_complete and mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0)
                        and band.target(state.assignment, mob, "primary")
                    break
                end
            end
            if not allowed then desired, target_id = nil, nil end
        end
        local walking = params.hunt and desired and desired.phase == "engaged" and target_id == state.target_id
            and not desired.hold_position and state.plan and (desired.route_target_id and previous_walk
                or state.edge_index == #state.plan and state.plan[state.edge_index].kind == "walk")
        if params.hunt then state.target_id = target_id end
        if params.hunt and not env.dialog_open and hunt_jump(state, env, world, graph, desired) then return true end
        if desired and desired.phase == "positioning" and not band.inside(state.assignment, desired.x, desired.y) then
            finish(state, env, "blocked", "stance_outside_band")
            return true
        end
        if not walking and (not desired or desired.phase ~= "positioning") then
            release_owned(env)
            params.x, params.y = nil, nil
            state.plan, state.edge_index, state.edge_state = nil, nil, nil
            state.x, state.y = character.x, character.y
            if desired and desired.phase == "engaged" then
                -- 已经到达能出手的站位；同一场战斗下一次走位不累计上一次的失败。
                state.attempts, state.replans = 0, 0
                state.edge_attempts, state.edge_offset = 0, 0
            end
            if desired and desired.phase == "need_facing" then turn = desired.reason end
            if (turn == "left" or turn == "right") and character.on_ground
                and band.standing(state.assignment, character) and env.facing() ~= turn then
                if env.dialog_open then return wait_for_input(state, env, "waiting_dialog", "dialog_open") end
                player(env).move(turn)
                publish_state(state, env, "turning", turn)
            else
                publish_state(state, env, "holding", "awaiting_position")
            end
            return true
        end
        if not walking and (not params.x or (character.on_ground and (math.abs(desired.x - params.x) > params.tolerance
            or math.abs(desired.y - params.y) > params.tolerance))) then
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
        if graph.blocked_ropes and graph.blocked_ropes[state.rope_index] then
            release_move(env)
            finish(state, env, "blocked", "refuge_cross_map_rope")
            return true
        end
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
    if not params.hunt and not follow then cleanup_avoid(state, env.now) end
    -- 掉血不代表路线失效。抓绳、爬绳和跳跃各自按真实落点恢复；未按门时重做入口对齐。
    if hurt and portal and not portal_pending and state.edge_state and state.edge_state.ml == portal then
        release_move(env)
        state.edge_state = nil
        event(env, "movement.interrupt", {task_id = state.task_id, x = character.x, y = character.y})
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
            -- 按门未换图时，先按当前落点走回门口。旧物理帧或未放开的方向键不能产生新边沿。
            if leg.sent_at then
                local pose = character.physics
                -- 按门时缺读，恢复的第一帧只作为基准，下一次更新才能再试。
                if not leg.update and pose then leg.update = pose.update_id end
                if env.now - leg.sent_at < 2 or not leg.update or not pose or not pose.update_id
                    or pose.update_id <= leg.update or not character.action_idle or not crossing.released(env.player) then
                    return wait_for_input(state, env, "waiting_portal")
                end
            end
            if env.dialog_open then return wait_for_input(state, env, "waiting_dialog", "dialog_open") end
            local ok, reason = crossing.activate(leg, env, scene, character)
            if not ok then
                finish(state, env, "blocked", reason)
            else
                if leg.releasing then
                    state.plan, state.edge_index, state.edge_state = nil, nil, nil
                end
                publish_state(state, env, leg.releasing and "waiting_portal" or "settling")
            end
            return true
        end
        finish(state, env, "arrived")
        return true
    end
    if leg then leg.settling = nil end
    if follow then params.chasing = true end
    if not params.hunt and not params.maintenance and not params.position_topic and not params.refuge
        and (params.goal_kind == "platform" or params.goal_kind == "point") and character.on_ground
        and env.character and env.character.movement and not committed(state) then
        local m, last = env.character.movement, state.quoted
        if not last or last.speed ~= m.max_speed or last.height ~= m.max_jump_height or hurt then
            if last then state.plan = nil end
            state.quoted = {speed = m.max_speed, height = m.max_jump_height}
            -- 估价只用于比较沿途位移技能；全图去回程超出一批时，保留普通导航，不授权技能。
            local permitted = params.auto_motion and not last and not hurt and not env.dialog_open and env.real_now ~= nil
                and displacement.clear(world, character.x, params.x, character.y)
            local trip, reason = displacement.estimate(graph, env.character, goal_platform, params.x, state.avoid,
                permitted, PLAN_BATCH)
            local quote = trip or {}
            quote.task_id, quote.reason, quote.x, quote.y, quote.goal_x = state.task_id, reason, character.x, character.y, params.x
            quote.speed, quote.height, quote.mp_before = m.max_speed, m.max_jump_height, character.mp
            if quote.skill_id then
                quote.start, quote.hp, quote.generation = env.now, character.hp, world.scene_generation
                state.displacement = quote
                publish_state(state, env, "displacing")
                return true
            end
            event(env, "movement.quote", quote)
        end
    end
    if not state.plan then
        local planned, reason = plan_from(state, graph, character, goal_platform, env)
        if reason == "planning" then return wait_for_input(state, env, "replanning", reason) end
        if not planned then
            if reason == "planning_changed" or tostring(reason or ""):match("^unsupported") then
                return replan(state, env, reason)
            end
            finish(state, env, "blocked", reason)
            return true
        end
        if reason == "planned" then publish_state(state, env, "executing", "plan") end
    end
    -- 已到达、跟随驻足、等待目标和无路都不用关窗。只有准备走下一条边时才申请。
    if env.dialog_open then return wait_for_input(state, env, "waiting_dialog", "dialog_open") end
    if not edge_step(state, env, world, character, graph) then return true end
    if state.params.avoid_damage then escort_walk(state, character) end
    publish_state(state, env, "executing")
    return true
end

local function run(state, env)
    local task = read_task(env)
    if state.task_id and not state.params.hunt and env.real_now and state.last_real_step
        and env.real_now - state.last_real_step >= protocol.TASK_TTL_MS / 1000 then
        -- 普通移动和跟随按复帧后的实际位置重新规划，不续按旧跳抓或助跑。
        -- 同图门仍由原边核实落点和时限，跨图门已派发的记录也不能丢。
        local ml = state.edge_state and state.edge_state.ml
        if not ml or ml.edge.kind ~= "portal" then
            release_owned(env)
            state.plan, state.edge_index, state.edge_state = nil, nil, nil
            state.last_jump = nil
            state.edge_attempts, state.edge_offset = 0, 0
        elseif not ml.pressed_at then
            ml.phase = "align"
        end
        if state.crossing then state.crossing.settling = nil end
    end
    state.last_real_step = env.real_now
    tick(state, env, task)
    -- 跨图后核实原生放键也是在处理本任务，不能让失联判定抢走过门结果。
    if task and not task.value.hunt and state.task_id == task.value.task_id
        and state.phase ~= "paused" and not (state.finishing and state.finishing.status == "cancelled") then
        protocol.ack(env, task.value)
    end
end

function M.step(state, env)
    if type(state) ~= "table" or type(env) ~= "table" then return false, "invalid_context" end
    env.now = tonumber(env.now) or 0
    local ok, result = pcall(run, state, env)
    if not ok then
        -- 跳拍不提交终态，但保留 Lua 内存；此时写 finished_task_id 会让后续派发永久失去确认。
        if protocol.is_budget_error(result) then
            release_owned(env)
            error(result, 0)
        end
        finish(state, env, "failed", "runtime_error")
        return false, tostring(result)
    end
    return true
end

return M
