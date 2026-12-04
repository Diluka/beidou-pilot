-- 通用导航目标处理器（P2 第一版 + movement/combat 最小协同）：把点/平台目标拆成
-- 一个 movement 任务；`avoid_damage=true` 时再并发一个 combat 任务，沿路用
-- area_continuous directive 清怪，movement 到达后由调度器收掉剩余战斗任务。
--
-- Handler 只做拆解和终态判定，不写动作；movement 独占 move 槽，combat 独占 skill 槽。
local M = {}

local KINDS = {point = true, platform = true}
local COMBAT_REGION_FIELDS = {"region_left", "region_top", "region_right", "region_bottom"}

local function combat_params(target)
    local params = {mode = "area_continuous"}
    for _, field in ipairs(COMBAT_REGION_FIELDS) do
        local value = tonumber(target[field])
        if value == nil then error("invalid_combat_region:" .. field) end
        params[field] = value
    end
    for _, field in ipairs({"skill_id", "proximity_range", "hp_floor"}) do
        local value = tonumber(target["combat_" .. field])
        if value ~= nil then params[field] = value end
    end
    return params
end

function M.start(goal, _now)
    local spec = goal.spec
    local target = type(spec.target) == "table" and spec.target or {}
    local kind = target.kind or "point"
    if not KINDS[kind] then error("invalid_target_kind:" .. tostring(kind)) end
    if kind == "point" then
        if type(target.x) ~= "number" or type(target.y) ~= "number" then error("invalid_target_point") end
    elseif type(target.platform) ~= "number" then
        error("invalid_target_platform")
    end
    local params = {
        goal_kind = kind,
        x = tonumber(target.x),
        y = tonumber(target.y),
        platform = tonumber(target.platform),
        tolerance = tonumber(target.tolerance) or 12,
        stay_after_arrival = target.stay_after_arrival == true,
    }
    if type(target.block) == "string" and target.block ~= "" then params.block = target.block end
    local tasks = {{
        executor = "movement",
        slots = {"move"},
        params = params,
    }}
    if target.avoid_damage == true then
        tasks[#tasks + 1] = {
            executor = "combat",
            slots = {"skill"},
            params = combat_params(target),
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
