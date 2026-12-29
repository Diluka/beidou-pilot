-- 首行：版本、等级行数。技能行：技能 ID、等级、稀疏整数属性。
local M = {}

local function parse(text)
    if not text then return end
    local lines = text:gmatch("([^\n]*)\n")
    local header = lines()
    if not header then return end
    local count = tonumber(header:match("^1\t(%d+)$"))
    if not count or count == 0 then return end
    local skills = {}
    for _ = 1, count do
        local line = lines()
        if not line then return end
        local id, level, fields = line:match("^(%d+)\t(%d+)\t(.+)$")
        id, level = tonumber(id), tonumber(level)
        if not id or id == 0 or id > 2147483647 or level == 0 or level > 255 then return end
        local levels = skills[id] or {}
        if levels[level] then return end
        local values = {}
        for field in (fields .. "\t"):gmatch("([^\t]*)\t") do
            local key, value = field:match("^(%a+)=(-?%d+)$")
            value = tonumber(value)
            if not key or values[key] or value < -2147483648 or value > 2147483647 then return end
            values[key] = value
        end
        levels[level] = values
        skills[id] = levels
    end
    if text:sub(-1) ~= "\n" or lines() then return end
    return { skills = skills }
end

function M.read(path)
    if type(path) ~= "string" or path == "" then return nil, "condition_catalog_unavailable" end
    local file = io.open(path, "rb")
    if not file then return nil, "condition_catalog_unavailable" end
    local text = file:read("*a")
    file:close()
    local catalog = parse(text)
    if not catalog then return nil, "condition_catalog_invalid" end
    return catalog
end

return M
