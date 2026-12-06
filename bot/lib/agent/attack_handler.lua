-- combat Goal 处理器（#816）：把 attack Goal 拆成一个 combat 任务。
--
-- Goal 只表示一场战斗会话；directive（内联参数或共享事实主题）决定区域/模式/目标，
-- 更新 directive 不重建 Goal。Handler 只做拆解和终态判定，不写动作。
local M = {}

local DIRECTIVE_FIELDS = {
    "mode", "region_left", "region_top", "region_right", "region_bottom",
    "object_ids", "selection_epoch", "focus_object_id", "map_id",
}

function M.start(goal, _now)
    local spec = goal.spec
    local params = {}
    local directive = type(spec.directive) == "table" and spec.directive or {}
    for _, field in ipairs(DIRECTIVE_FIELDS) do
        if directive[field] ~= nil then params[field] = directive[field] end
    end
    if type(spec.directive_topic) == "string" and spec.directive_topic ~= "" then
        params.directive_topic = spec.directive_topic
    end
    if type(spec.hp_floor) == "number" then params.hp_floor = spec.hp_floor end
    if type(spec.skill_id) == "number" then params.skill_id = spec.skill_id end
    if params.mode == nil and params.directive_topic == nil then error("invalid_directive") end
    if params.mode == "objects" and params.object_ids == nil and params.directive_topic == nil then
        error("invalid_object_ids")
    end
    if spec.range_policy == "proximity" then
        -- 仅 dev 真机验收使用，见 lib/combat/executor.lua 的同类说明。
        params.proximity_range = tonumber(spec.proximity_range) or 90
    end
    local tasks = {}
    -- 快捷战斗自动接近：movement 先走到目标侧落点并完成朝向，combat 同时等待目标进射程。
    if type(spec.approach_x) == "number" and type(spec.approach_y) == "number" then
        tasks[#tasks + 1] = {
            executor = "movement",
            slots = {"move"},
            params = {
                goal_kind = "point",
                x = spec.approach_x,
                y = spec.approach_y,
                tolerance = 24,
                stay_after_arrival = true,
            },
        }
    end
    tasks[#tasks + 1] = {
        executor = "combat",
        slots = {"skill"},
        params = params,
    }
    return tasks
end

function M.on_result(_goal, task, result)
    if task.executor == "movement" then
        if result.status == "arrived" then return nil end
        return {status = "failed", reason = "approach_" .. tostring(result.reason or result.status)}
    end
    if result.status == "cleared" then return {status = "done"} end
    return {status = "failed", reason = result.reason or result.status}
end

return M
