-- 动作代理客户端（T4.2c 切片 1）：插件会话把 item 槽动作请求发到事件总线，
-- 由主控校验仲裁租约后在自己的会话提交，实现 item 槽单一写者。
--
-- 事件值只支持浅层标量，请求只携带字符串、布尔和整数；非法输入在本地拒绝，
-- 不占用总线容量。request_id 在会话内单调递增，格式
-- `action:<plugin>:<tick>:<seq>`，字符集与长度符合事件总线主题/ID 约定。
local SESSION_KEY = "action_client"
local MAX_ID_BYTES = 128
local MAX_ITEM_ID = 2147483647
local REQUEST_TTL_MS = 2000
local OPS = {use_item = true, release_item = true}

local M = {}

local function valid_id(value)
    if type(value) ~= "string" then return false end
    local length = #value
    return length > 0 and length <= MAX_ID_BYTES and value:match("^[%w_.:%-]+$") ~= nil
end

-- 会话内序号缓存：事件总线容量按未过期事件计数，请求频率由调用方决定；
-- 这里只保证同一会话的 request_id 唯一且可审计。
local function next_request_id(context, plugin_id)
    if type(context.state) ~= "table" then return nil, "state_unavailable" end
    local memory = context.state[SESSION_KEY]
    if type(memory) ~= "table" then
        memory = {seq = 0}
        context.state[SESSION_KEY] = memory
    end
    memory.seq = memory.seq + 1
    local tick = context.tick and context.tick.index
    if type(tick) ~= "number" or tick ~= tick then tick = 0 end
    return "action:" .. plugin_id .. ":" .. tostring(tick) .. ":" .. tostring(memory.seq)
end

-- 发布一条动作请求。成功返回 request_id；失败返回 nil, reason 且不发布。
-- fields: op=use_item 时 item 为 int32 物品 ID；release_item 不带 item。
-- lease 为当前仲裁 grant 的 request_id（release_item 可省略或为空字符串）。
function M.request(context, plugin_id, slot, op, fields)
    if type(context) ~= "table" then return nil, "invalid_context" end
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return nil, "events_unavailable" end
    if not valid_id(plugin_id) then return nil, "invalid_plugin" end
    if not valid_id(slot) then return nil, "invalid_slot" end
    if not OPS[op] then return nil, "unknown_op" end
    if fields ~= nil and type(fields) ~= "table" then return nil, "invalid_fields" end
    fields = fields or {}
    local item
    if op == "use_item" then
        item = fields.item
        if type(item) ~= "number" or item % 1 ~= 0 or item < 1 or item > MAX_ITEM_ID then
            return nil, "invalid_item"
        end
    elseif fields.item ~= nil then
        return nil, "invalid_item"
    end
    local lease = fields.lease
    if op == "use_item" then
        if not valid_id(lease) then return nil, "invalid_lease" end
    elseif lease ~= nil and lease ~= "" and not valid_id(lease) then
        return nil, "invalid_lease"
    end
    local reason = fields.reason
    if reason ~= nil
        and (type(reason) ~= "string" or #reason > MAX_ID_BYTES or not reason:match("^[%w_.:%-]+$")) then
        return nil, "invalid_reason"
    end
    local request_id, request_reason = next_request_id(context, plugin_id)
    if not request_id then return nil, request_reason end
    if #request_id > MAX_ID_BYTES then return nil, "request_id_too_long" end
    local payload = {
        plugin = plugin_id,
        request_id = request_id,
        lease = lease or "",
        slot = slot,
        op = op,
        item = item,
        reason = reason,
    }
    local called, seq, publish_error = pcall(api.publish, "action.request", payload,
        {level = "urgent", ttl_ms = REQUEST_TTL_MS})
    if not called then return nil, "publish_failed:" .. tostring(seq) end
    if seq == nil then return nil, "publish_rejected:" .. tostring(publish_error) end
    return request_id, nil
end

return M
