-- 减伤偏好只附带沿途防御；站位和终态始终由原导航任务决定。
--
-- Handler 只做拆解和终态判定，不写动作；movement 独占 move 槽，combat 独占 skill 槽。
local M = {}

local KINDS = {point = true, platform = true, crossing = true, rope = true}

function M.start(goal, _now)
    local spec = goal.spec
    if spec.kind == "follow" then
        -- 同图只传一次身份和距离；实时坐标由持有移动槽的会话从当拍场景获取。
        if type(spec.target) ~= "string" or spec.target == "" or type(spec.target_id) ~= "number" or spec.target_id <= 0
            or type(spec.map_id) ~= "number" or type(spec.scene_generation) ~= "number"
            or type(spec.stop_distance) ~= "number" or type(spec.follow_distance) ~= "number"
            or spec.stop_distance <= 0 or spec.follow_distance <= spec.stop_distance then
            error("invalid_follow_target")
        end
        return {{executor = "movement", slots = {"move"}, params = {
            goal_kind = "follow", request_id = spec.request_id, target = spec.target, target_id = spec.target_id,
            map_id = spec.map_id, scene_generation = spec.scene_generation,
            follow_distance = spec.follow_distance, stop_distance = spec.stop_distance,
        }}}
    end
    local target = type(spec.target) == "table" and spec.target or {}
    local kind = target.kind or "point"
    if not KINDS[kind] then error("invalid_target_kind:" .. tostring(kind)) end
    if kind == "point" or kind == "crossing" or kind == "rope" then
        if type(target.x) ~= "number" or type(target.y) ~= "number" then error("invalid_target_point") end
        if kind == "rope" and type(target.rope) ~= "number" then error("invalid_target_rope") end
    elseif type(target.platform) ~= "number" then
        error("invalid_target_platform")
    end
    local params = {
        goal_kind = kind,
        maintenance = target.maintenance,
        x = tonumber(target.x),
        y = tonumber(target.y),
        platform = tonumber(target.platform),
        rope = target.rope,
        map_id = target.map_id,
        scene_generation = target.scene_generation,
        tolerance = tonumber(target.tolerance) or 12,
        stay_after_arrival = target.stay_after_arrival == true,
    }
    if type(target.block) == "string" and target.block ~= "" then params.block = target.block end
    if kind == "crossing" then
        if type(target.map_id) ~= "number" or target.map_id <= 0 or target.map_id >= 999999999
            or type(target.target_map_id) ~= "number" or target.target_map_id <= 0 or target.target_map_id >= 999999999
            or target.target_map_id == target.map_id or type(target.portal) ~= "string" or target.portal == "" then
            error("invalid_crossing")
        end
        params.map_id, params.target_map_id, params.portal = target.map_id, target.target_map_id, target.portal
        params.request_id = spec.request_id
    end
    local tasks = {{
        executor = "movement",
        slots = {"move"},
        params = params,
    }}
    if kind ~= "crossing" and target.avoid_damage == true then
        params.avoid_damage, params.request_id = true, spec.request_id
        params.auto_motion = (kind == "point" or kind == "platform") and not target.maintenance
            and not target.combat_skill_id and not target.combat_proximity_range
        tasks[#tasks + 1] = {
            executor = "combat",
            slots = {"skill"},
            params = {
                mode = "area_continuous", escort = true, request_id = spec.request_id, map_id = target.map_id,
                skill_id = target.combat_skill_id, proximity_range = target.combat_proximity_range,
                hp_floor = target.combat_hp_floor,
                -- 旧调用方指定的区域仅用于额外限界，不能取代当前行走段。
                region_left = target.region_left, region_right = target.region_right,
                region_top = target.region_top, region_bottom = target.region_bottom,
            },
        }
    end
    return tasks
end

function M.on_result(_goal, task, result)
    -- combat 任务的失败/need_escape 不结束导航目标；到达与否由 movement 决定。
    if task.executor == "combat" then return nil end
    if result.status == "arrived" then return {status = "done"} end
    return {status = "failed", reason = result.reason or result.status}
end

return M
