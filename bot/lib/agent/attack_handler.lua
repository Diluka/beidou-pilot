-- 通用攻击目标处理器（C2）：把 attack Goal 拆成一个 combat 任务。
-- 只做拆解和终态判定，不写动作；位置/朝向由上层在需要时组合 movement。
local M = {}

function M.start(goal, _now)
    local target = type(goal.spec.target) == "table" and goal.spec.target or {}
    local object_id = tonumber(target.object_id)
    local nearest = object_id == nil and target.kind == "nearest"
    if not nearest and (not object_id or object_id <= 0) then error("invalid_target_object") end
    local params = {
        target_id = object_id or 0,
        target_kind = nearest and "nearest" or "object",
    }
    if nearest then params.radius = tonumber(target.radius) or 300 end
    if type(target.attack_mode) == "string" and target.attack_mode ~= "" then
        params.attack_mode = target.attack_mode
    end
    if type(target.skill_id) == "number" then params.skill_id = target.skill_id end
    if type(target.hp_floor) == "number" then params.hp_floor = target.hp_floor end
    if target.range_policy == "proximity" then
        params.range_policy = "proximity"
        params.proximity_range = tonumber(target.proximity_range) or 90
    end
    if type(target.max_attacks) == "number" then params.max_attacks = target.max_attacks end
    return {{
        executor = "combat",
        slots = {"skill"},
        params = params,
    }}
end

function M.on_result(_goal, _task, result)
    if result.status == "cleared" then return {status = "done"} end
    return {status = "failed", reason = result.reason or result.status}
end

return M
