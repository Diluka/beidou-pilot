-- 一轮分区累计检查次数（不是去重怪物数）。事件限频不影响计数；结束前补最后一份。
local band = require("lib.hunt.band")
local M = {}

function M.new(a, task_id)
    local counts = {task_id = task_id, scope_seq = a.scope_seq, generation = a.generation,
        x_min = a.x_min, x_max = a.x_max, x_max_inclusive = a.x_max_inclusive, assist_px = a.assist_px,
        terrain_version = a.terrain_version}
    for _, kind in ipairs({"primary", "edge", "clear", "escort", "stance"}) do
        for _, metric in ipairs({"checked", "blocked", "sent", "violations"}) do
            counts[kind .. "_" .. metric] = 0
        end
    end
    return {counts = counts}
end

function M.check(audit, kind, permitted)
    if audit then
        local counts = audit.counts
        counts[kind .. "_checked"] = counts[kind .. "_checked"] + 1
        if not permitted then counts[kind .. "_blocked"] = counts[kind .. "_blocked"] + 1 end
        audit.changed = true
    end
    return permitted
end

function M.room(a, audit, standable)
    if not audit then return band.room(a, standable) end
    return function(x, y, tolerance)
        return M.check(audit, "stance", band.inside(a, x, y)) and (not standable or standable(x, y, tolerance))
    end
end

-- 在外部接口接受后以实际提交的坐标复核，不能用候选数或节流日志推导。
function M.sent(state, kind, point, target)
    local a, counts = state.assignment, state.audit.counts
    counts[kind .. "_sent"] = counts[kind .. "_sent"] + 1
    local scope = kind == "edge" and "edge" or "primary"
    if not band.inside(a, point.x, point.y) or kind ~= "stance" and not band.target(a, target, scope) then
        counts[kind .. "_violations"] = counts[kind .. "_violations"] + 1
    end
    state.audit.changed = true
    return counts[kind .. "_sent"]
end

function M.flush(state, env, final)
    local audit = state.audit
    if not audit or not audit.changed or not env.event then return end
    local now = env.real_now or env.now
    if not final and audit.next_at and now < audit.next_at then return end
    audit.next_at = now + 5
    local snapshot = {}
    for key, value in pairs(audit.counts) do snapshot[key] = value end
    if env.event("combat.audit", snapshot, {level = "normal", ttl_ms = 5000}) ~= false then audit.changed = false end
end

return M
