-- 配置读取集中层（T5-B）：把 config.conf 等多份行式 key=value 配置的读取与解析
-- 收口到一处，调用点只保留各自的缓存时机与开关判定。
--
-- 本模块不缓存：state 每次 new() 重读、world 在模块级缓存首次读取、raw 开关按
-- 会话缓存一次，缓存结构都由调用点自己持有。运行时使用全局 io.open，
-- 离线测试可替换全局 io.open 注入配置。
local M = {}

local DEFAULT_ROOT = "/work/bot"

-- 行式 key=value 解析：重复键 last-wins，不匹配的行（空行、注释、未知格式）忽略；
-- 文件缺失返回 nil，供调用点区分“未配置”与“空配置”。
function M.read(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local values = {}
    for line in file:lines() do
        local key, value = line:match("^([%w_]+)=(.*)$")
        if key then values[key] = value end
    end
    file:close()
    return values
end

-- 读取 <root>/config.conf；root 缺省为 /work/bot。
function M.read_values(root)
    return M.read((root or DEFAULT_ROOT) .. "/config.conf")
end

-- 读取单个开关或数值：文件或键缺失返回 default。布尔默认沿用现行 raw reader 的
-- `value ~= "0"` 判定（非 "0" 一律为真）；数值默认按 tonumber 解析，非法值回退
-- default（与 sustain 现行的 `tonumber(value) or 0` 等价）。
function M.flag(root, key, default)
    local values = M.read_values(root)
    local raw = values and values[key]
    if raw == nil then return default end
    if type(default) == "number" then
        local parsed = tonumber(raw)
        if parsed ~= nil then return parsed end
        return default
    end
    return raw ~= "0"
end

-- 现行 bot_root 优先级：context.state.bot_root、context.bot_root、/work/bot。
function M.root(context)
    local state = type(context) == "table" and context.state
    if type(state) == "table" and state.bot_root then return state.bot_root end
    if type(context) == "table" and context.bot_root then return context.bot_root end
    return DEFAULT_ROOT
end

return M
