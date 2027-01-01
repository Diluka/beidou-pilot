local M = {}

-- 原生返回值把角色 ID、位集分段编号等数字键转成字符串。
function M.numbered(rows)
    local result = {}
    for key, value in pairs(rows or {}) do
        result[tonumber(key)] = value
    end
    return result
end

-- 调用方确认身份与事务可续接后，只保留题目进度。不接管移动、窗口或站稳计时。
function M.capture(s)
    if not s.tried then return end
    return {
        group = s.group,
        anchor = s.anchor,
        leader_spot = s.leader_spot,
        drawn = s.drawn,
        tried = s.tried,
        targets = s.targets,
        wrong = s.wrong,
        changed = s.changed,
        unreported = s.unreported,
    }
end

function M.restore(r)
    return {
        move = {},
        x = {},
        y = {},
        tried = M.numbered(r.tried),
        targets = M.numbered(r.targets),
        group = r.group,
        anchor = r.anchor,
        leader_spot = r.leader_spot,
        drawn = r.drawn,
        wrong = r.wrong,
        changed = r.changed,
        unreported = r.unreported,
    }
end

return M
