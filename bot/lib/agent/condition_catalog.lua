-- 首行：版本、等级行数。各行：技能 ID、等级、稀疏的原版整数属性（保留负数和显式 0）。
local M = {}

local function parse(text)
    if not text or text:sub(-1) ~= "\n" then return end
    local lines = text:gmatch("([^\n]*)\n")
    local header = lines():match("^1\t(%d+)$")
    local count = tonumber(header)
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
    if not lines() then return { skills = skills } end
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
