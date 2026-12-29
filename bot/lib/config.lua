-- 配置读取集中层（T5-B）：把 config.conf 等多份行式 key=value 配置的读取与解析
-- 收口到一处，调用点只保留各自的缓存时机与开关判定。
--
-- 主控每拍固定一次配置快照；独立执行会话没有快照时直接读取。
local M = {}

local DEFAULT_ROOT = "/work/bot"

-- 行式 key=value 解析：重复键 last-wins，不匹配的行（空行、注释、未知格式）忽略；
-- 文件缺失返回 nil，供调用点区分“未配置”与“空配置”。
function M.read(path)
    local file, _, errno = io.open(path, "r")
    if not file then return nil, errno end
    local values = {}
    for line in file:lines() do
        local key, value = line:match("^([%w_]+)=(.-)\r?$")
        if key == "target_job" and values.target_job ~= nil then values.target_job_duplicate = true end
        if key then values[key] = value end
    end
    file:close()
    return values
end

-- 读取 <root>/config.conf；root 缺省为 /work/bot。
local current_root, current, revision
function M.read_values(root)
    if current and current_root == (root or DEFAULT_ROOT) then return current end
    local values, errno = M.read((root or DEFAULT_ROOT) .. "/config.conf")
    if errno and errno ~= 2 then error("management_config_unreadable") end
    return values
end

local modules = {
    "hunt", "potions", "buffs", "refuge", "restock", "sell_items", "sell_equipment", "buy_equipment", "equip",
    "ap", "sp", "advance", "revive", "return_trip", "pet", "pet_buy", "cash", "rewards", "travel", "paid_travel",
    "scroll", "party", "coordination", "chat", "quest", "metrics", "map_heat", "buff_items", "manuals", "expand",
}
local legacy = {
    ap = "resident_ap_enabled", sp = "resident_sp_enabled", rewards = "resident_rewards_enabled",
    equip = "resident_equipment_enabled", sell_equipment = "resident_equipment_enabled",
    potions = "resident_condition_enabled", buffs = "resident_condition_enabled", revive = "resident_condition_enabled",
    buff_items = "resident_condition_enabled",
    metrics = "metrics_enabled", map_heat = "map_heat_enabled", refuge = "idle_refuge_delay",
}

local function enabled(values, key)
    local raw = values["manage_" .. key]
    if raw ~= nil then return raw == "1" end
    if key == "manuals" or key == "expand" then return false end
    if key == "coordination" then return not values.coordination or values.coordination == "auto" end
    return tonumber(values[legacy[key]]) ~= 0
end

function M.enabled(root, key)
    return enabled(M.read_values(root) or {}, key)
end

-- 回报当拍实际组合和保存批次。手改配置也能核对，旧心跳不会确认下一次相同的组合。
local function fingerprint(values)
    local names = {}
    for _, key in ipairs(modules) do
        if enabled(values, key) then names[#names + 1] = key end
    end
    local target = values.target_job or "0"
    if values.target_job_duplicate then target = "duplicate"
    elseif target ~= "0" and not target:match("^%d%d%d$") then target = "invalid" end
    local generation = values.management_generation or ""
    local suffix = #generation == 16 and generation:match("^[0-9a-f]+$") and ":" .. generation or ""
    return table.concat(names, ",") .. ":" .. target .. suffix
end

function M.refresh(root, legacy_purchase_off)
    current_root = root or DEFAULT_ROOT
    current = nil
    current = M.read_values(current_root) or {}
    if legacy_purchase_off and not current.manage_buy_equipment then current.manage_buy_equipment = "0" end
    revision = fingerprint(current)
    return revision
end

function M.revision(root)
    if current and current_root == (root or DEFAULT_ROOT) then return revision end
    return fingerprint(M.read_values(root) or {})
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
