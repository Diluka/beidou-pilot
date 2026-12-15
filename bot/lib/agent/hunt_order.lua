-- 一次同图狩猎只有一份带版本的决定。移动、战斗分别校验自己的归属，
-- 过期由 Runtime 的共享事实 TTL 判断；绝不沿用上次快照继续追怪。
local band = require("lib.hunt.band")
local M = {TOPIC = "agent.combat.directive"}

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
    local assignment = band.current(env, task)
    if order.scope_seq ~= (assignment and assignment.scope_seq) then return nil, "coord_scope_changed" end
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
    return order, nil, assignment
end

return M
