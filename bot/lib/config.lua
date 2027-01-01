-- 只消费工作台生成的托管投影，不读取账号或用户配置。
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

local current_root, current, revision
function M.read_values(root)
    if current and current_root == (root or DEFAULT_ROOT) then return current end
    local values = M.read((root or DEFAULT_ROOT) .. "/management.state")
    return values
end

local modules = {
    "hunt", "potions", "buffs", "refuge", "restock", "sell_items", "sell_equipment", "buy_equipment", "equip",
    "ap", "sp", "advance", "revive", "return_trip", "pet", "pet_buy", "cash", "rewards", "travel", "paid_travel",
    "scroll", "party", "coordination", "chat", "quest", "lpq", "metrics", "map_heat", "buff_items", "manuals", "expand",
}

local function enabled(values, key)
    return values["manage_" .. key] == "1"
end

function M.enabled(root, key)
    return enabled(M.read_values(root) or {}, key)
end

function M.any_enabled(root)
    local values = M.read_values(root) or {}
    for _, key in ipairs(modules) do
        if enabled(values, key) then return true end
    end
    return false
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

function M.refresh(root)
    current_root = root or DEFAULT_ROOT
    current = nil
    current = M.read_values(current_root) or {}
    revision = fingerprint(current)
    return revision
end

function M.revision(root)
    if current and current_root == (root or DEFAULT_ROOT) then return revision end
    return fingerprint(M.read_values(root) or {})
end

-- 现行 bot_root 优先级：context.state.bot_root、context.bot_root、/work/bot。
function M.root(context)
    local state = type(context) == "table" and context.state
    if type(state) == "table" and state.bot_root then return state.bot_root end
    if type(context) == "table" and context.bot_root then return context.bot_root end
    return DEFAULT_ROOT
end

return M
