-- 通用导航目标处理器（P2 第一版）：把一个静态点/平台目标拆成一个 movement 任务。
--
-- Handler 只做拆解和终态判定，不写动作；执行细节由 movement 执行体负责。
local M = {}

local KINDS = {point = true, platform = true}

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
    return {{
        executor = "movement",
        slots = {"move"},
        params = params,
    }}
end

function M.on_result(_goal, _task, result)
    if result.status == "arrived" then return {status = "done"} end
    return {status = "failed", reason = result.reason or result.status}
end

return M
