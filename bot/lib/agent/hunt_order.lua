-- 一次同图狩猎只有一份带版本的决定。移动、战斗分别校验自己的归属，
-- 过期由 Runtime 的共享事实 TTL 判断；绝不沿用上次快照继续追怪。
local band = require("lib.hunt.band")
local protocol = require("lib.agent.protocol")
local M = {TOPIC = "agent.combat.directive"}

-- 主控申请技能独占前，核实会被它打断的本端动作。只读原有短租约，绝不据此发起或续订任务。
function M.continuation(ctx, state, world)
    local request, sessions = state.active_request, state.sessions
    if not request or request.kind ~= "hunt" or request.character_id ~= world.character.id
        or request.map_id ~= world.map_id or request.scene_generation ~= world.scene_generation then return end
    local function read(role, topic)
        local worker = sessions["agent:" .. role]
        local fact = worker and worker.session_id and ctx.shared.read(topic)
        if fact and fact.session_id == worker.session_id then
            local v = fact.value
            if v and v.request_id == request.request_id and v.map_id == world.map_id
                and v.scene_generation == world.scene_generation then return v end
        end
    end
    local order = read("scheduler", M.TOPIC)
    if not order then return end
    local function feedback(role)
        local v = read(role, protocol.state_topic(role))
        if v and v.goal_id == order.goal_id and v.task_id == order[role .. "_id"] then
            -- 换分区时执行体可明确报告仍在完成上段，这不是按旧版继续赶路的许可。
            if role == "movement" and v.phase == "executing" and v.reason == "finishing_edge" then return v end
            if v.hunt_version == order.version and v.scope_seq == order.scope_seq then return v end
        end
    end
    local move = feedback("movement")
    if move and (move.phase == "executing" or move.phase == "jump_throw" or move.phase == "displacing") then
        if move.can_redirect == false or move.phase ~= "executing" or move.reason == "finishing_edge" then
            return "committed", order
        end
        if order.phase == "travel" or order.phase == "scout" then return "travel", order end
    end
    -- 无法确认执行反馈也要交还当前指令，避免交接停顿被误作等待。
    if order.phase ~= "fight" or not world.monsters_complete then return nil, order end
    local fight = feedback("combat")
    if not fight or fight.phase ~= "engaged" and fight.phase ~= "positioning" then return nil, order end
    for _, mob in ipairs(world.mobs or {}) do
        if mob.object_id == fight.target_id and mob.active ~= false and mob.hp_percent ~= 0 then
            return fight.phase, order, mob.object_id
        end
    end
    return nil, order
end

function M.read(state, task, world, env)
    local fact = env.read(task.directive_topic)
    local order = fact and fact.value
    if type(order) ~= "table" then return nil, "directive_missing" end
    if order.goal_id ~= task.goal_id or order.request_id ~= task.request_id then
        return nil, "directive_goal_mismatch"
    end
    local owner = order[task.executor .. "_id"]
    if owner and owner ~= task.task_id then return nil, "directive_task_mismatch" end
    if order.map_id ~= task.map_id or order.map_id ~= world.map_id then return nil, "map_mismatch" end
    if order.scene_generation ~= task.scene_generation or order.scene_generation ~= world.scene_generation then
        return nil, "scene_changed"
    end
    local version = math.tointeger(order.version)
    if not version or version < 1 or version < (state.hunt_order_version or 0) then
        return nil, "directive_stale"
    end
    local lease = band.current(env, task)
    if order.scope_seq ~= (lease and lease.scope_seq) then return nil, "coord_scope_changed" end
    local assignment = band.constraint(lease)
    if assignment and assignment.phase == "hold" and order.phase ~= "paused" then return nil, "coord_hold" end
    if assignment and assignment.platforms and order.phase ~= "paused" then
        if not assignment.zones or order.target_scope == "edge"
            or (order.phase == "fight" or order.phase == "travel") and not assignment.zones[order.platform] then
            return nil, "outside_band"
        end
    end
    if order.phase == "travel" or order.phase == "scout" then
        if type(order.x) ~= "number" or type(order.y) ~= "number" then return nil, "invalid_destination" end
        if not order.leave_rope and not band.inside(assignment, order.x, order.y) then return nil, "outside_band" end
    elseif order.phase ~= "fight" and order.phase ~= "wait" and order.phase ~= "paused" then
        return nil, "invalid_phase"
    end
    if order.phase == "fight" or order.phase == "travel" then
        if order.mode ~= "area_continuous" then return nil, "mode_invalid" end
        if type(order.platform) ~= "number" or type(order.region_left) ~= "number"
            or type(order.region_right) ~= "number" or type(order.region_top) ~= "number"
            or type(order.region_bottom) ~= "number" or order.region_left > order.region_right
            or order.region_top > order.region_bottom then
            return nil, "region_invalid"
        end
    end
    state.hunt_order_version = version
    return order, nil, assignment, lease
end

return M
