local M = {}

local function session_key(session_id)
    if type(session_id) ~= "string" or session_id == "" or #session_id > 128 then return nil end
    return (session_id:gsub(".", function(char) return string.format("%02x", char:byte()) end))
end

local function path_for(root, session_id)
    local key = session_key(session_id)
    if not key then return nil end
    return root .. "/survival-handoff-" .. key .. ".signal"
end

function M.publish(root, session_id, map_id, writer_id)
    local path = path_for(root, session_id)
    if not path then return false, "survival_session_invalid" end
    if type(map_id) ~= "number" or map_id <= 0 or map_id % 1 ~= 0 then
        return false, "survival_handoff_map_invalid"
    end
    local content = "safe_map=" .. string.format("%d", map_id) .. "\n"
    local current = io.open(path, "r")
    if current then
        local existing = current:read("*a")
        current:close()
        if existing == content then return true end
        return false, "survival_handoff_conflict"
    end

    local writer = session_key(writer_id) or "dynamic"
    local temporary = path .. "." .. writer .. ".tmp"
    local file = io.open(temporary, "w")
    if not file then return false, "survival_handoff_open_failed" end
    local written, write_error = file:write(content)
    local closed, close_error = file:close()
    if not written or not closed then
        os.remove(temporary)
        return false, "survival_handoff_write_failed:" .. tostring(write_error or close_error)
    end
    if os.rename(temporary, path) then return true end
    os.remove(temporary)
    current = io.open(path, "r")
    if current then
        local existing = current:read("*a")
        current:close()
        if existing == content then return true end
        return false, "survival_handoff_conflict"
    end
    return false, "survival_handoff_publish_failed"
end

function M.consume(root, session_id, map_id)
    local path = path_for(root, session_id)
    if not path then return false, "survival_session_invalid" end
    local file = io.open(path, "r")
    if not file then return false end
    local content, read_error = file:read("*a")
    local closed, close_error = file:close()
    if not content or not closed then
        return false, "survival_handoff_read_failed:" .. tostring(read_error or close_error)
    end
    local target = content:match("^safe_map=(%d+)\n$")
    target = target and tonumber(target)
    if not target or target <= 0 then return false, "survival_handoff_invalid" end
    if map_id ~= target then return false end
    if not os.remove(path) then return false, "survival_handoff_remove_failed" end
    return true, target
end

return M
