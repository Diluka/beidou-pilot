-- 将持久化状态或收据编码成可重新加载的 Lua 表。
local MAX_BYTES = 64 * 1024

local function is_identifier(key)
    return type(key) == "string" and key:match("^[%a_][%w_]*$") ~= nil and not key:match("^__")
end

local function escape(value)
    return (value:gsub("\\", "\\\\"):gsub("\"", "\\\""):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t"))
end

local function serialize_value(value, depth, seen, out)
    if depth > 8 then return false, "depth" end
    local kind = type(value)
    if kind == "nil" then return true
    elseif kind == "boolean" or kind == "number" then
        out[#out + 1] = tostring(value)
        return true
    elseif kind == "string" then
        out[#out + 1] = "\"" .. escape(value) .. "\""
        return true
    elseif kind ~= "table" then
        return false, "unsupported:" .. kind
    end
    if seen[value] then return false, "cycle" end
    seen[value] = true
    out[#out + 1] = "{"
    local first = true
    for key, item in pairs(value) do
        if type(key) ~= "string" and type(key) ~= "number" then
            return false, "unsupported_key"
        end
        if not first then out[#out + 1] = "," end
        first = false
        if type(key) == "number" then
            out[#out + 1] = "[" .. tostring(key) .. "]="
        elseif is_identifier(key) then
            out[#out + 1] = key .. "="
        else
            out[#out + 1] = "[\"" .. escape(key) .. "\"]="
        end
        local ok, reason = serialize_value(item, depth + 1, seen, out)
        if not ok then return false, reason end
    end
    seen[value] = nil
    out[#out + 1] = "}"
    return true
end

return function(store)
    if type(store) ~= "table" then return nil, "store_not_table" end
    local parts = {}
    parts[#parts + 1] = "return "
    local ok, reason = serialize_value(store, 0, {}, parts)
    if not ok then return nil, reason end
    local text = table.concat(parts)
    if #text > MAX_BYTES then return nil, "too_large:" .. tostring(#text) end
    return text
end
