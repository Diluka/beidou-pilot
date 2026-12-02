-- 动作代理客户端（T4.2c）：插件会话把动作请求发到事件总线，由主控校验仲裁
-- 租约后在自己的会话提交，实现对应动作槽的单一写者。
--
-- 已代理的槽位：item（use_item/release_item，切片 1）；equip/auto_ap/skill_up
-- （养成最终事务，切片 2）。逐帧行为槽（move/skill/pickup）仍由租约持有者在
-- 自己的会话提交（范围见 docs/BOT_FRAMEWORK.md §5.4/§9.3.4）。
--
-- 事件值只支持浅层标量，请求只携带字符串、布尔和整数；非法输入在本地拒绝，
-- 不占用总线容量。request_id 在会话内单调递增，格式
-- `action:<plugin>:<tick>:<seq>`，字符集与长度符合事件总线主题/ID 约定。
local SESSION_KEY = "action_client"
local MAX_ID_BYTES = 128
local MAX_INT32 = 2147483647
local MAX_OBJECT_REF_BYTES = 256
local MIN_DESTINATION_SLOT = -51
local MAX_DESTINATION_SLOT = -1
local REQUEST_TTL_MS = 2000
-- op -> 必须使用的动作槽；槽名参与仲裁，请求不能自行改绑其他槽。
local OPS = {
    use_item = "item",
    release_item = "item",
    equip = "equip",
    auto_ap = "auto_ap",
    skill_up = "skill_up",
}

local M = {}

local function valid_id(value)
    if type(value) ~= "string" then return false end
    local length = #value
    return length > 0 and length <= MAX_ID_BYTES and value:match("^[%w_.:%-]+$") ~= nil
end

local function valid_int32(value)
    return type(value) == "number" and value % 1 == 0 and value >= 1 and value <= MAX_INT32
end

local function valid_object_ref(value)
    return type(value) == "string" and #value > 0 and #value <= MAX_OBJECT_REF_BYTES
end

local function valid_destination_slot(value)
    return type(value) == "number" and value % 1 == 0
        and value >= MIN_DESTINATION_SLOT and value <= MAX_DESTINATION_SLOT
end

local function session_memory(context)
    if type(context.state) ~= "table" then return nil end
    local memory = context.state[SESSION_KEY]
    if type(memory) ~= "table" then
        memory = {seq = 0}
        context.state[SESSION_KEY] = memory
    end
    return memory
end

-- 会话内序号缓存：事件总线容量按未过期事件计数，请求频率由调用方决定；
-- 这里只保证同一会话的 request_id 唯一且可审计。
local function next_request_id(context, plugin_id, memory)
    memory.seq = memory.seq + 1
    local tick = context.tick and context.tick.index
    if type(tick) ~= "number" or tick ~= tick then tick = 0 end
    return "action:" .. plugin_id .. ":" .. tostring(tick) .. ":" .. tostring(memory.seq)
end

-- 动作代理是否启用：事件总线可用且角色 config.conf 未写 action_proxy=0。
-- 与 survival 的读法一致，按会话缓存一次；运行中修改配置需要重启 Bot。
function M.enabled(context, bot_root)
    if type(context) ~= "table" then return false end
    local memory = session_memory(context)
    if not memory then return false end
    if memory.enabled ~= nil then return memory.enabled end
    local api = context.events
    local enabled = type(api) == "table" and type(api.publish) == "function"
    if enabled then
        local file = io.open((bot_root or "/work/bot") .. "/config.conf", "r")
        if file then
            for line in file:lines() do
                local key, value = line:match("^([%w_]+)=(.*)$")
                if key == "action_proxy" then enabled = value ~= "0" end
            end
            file:close()
        end
    end
    memory.enabled = enabled
    return enabled
end

-- 发布一条动作请求。成功返回 request_id；失败返回 nil, reason 且不发布。
-- op=use_item 时 fields.item 为 int32 物品 ID；
-- op=equip 时 fields.object_ref 为不透明白名单引用、fields.destination_slot 为 -51..-1 的整数；
-- op=skill_up 时 fields.skill_id 为正 int32；
-- op=auto_ap / release_item 不带参数。
-- lease 为当前仲裁 grant 的 request_id（release_item 可省略或为空字符串）。
function M.request(context, plugin_id, slot, op, fields)
    if type(context) ~= "table" then return nil, "invalid_context" end
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return nil, "events_unavailable" end
    if not valid_id(plugin_id) then return nil, "invalid_plugin" end
    if not valid_id(slot) then return nil, "invalid_slot" end
    local expected_slot = OPS[op]
    if expected_slot == nil or expected_slot ~= slot then return nil, "unknown_op" end
    if fields ~= nil and type(fields) ~= "table" then return nil, "invalid_fields" end
    fields = fields or {}
    local item, object_ref, destination_slot, skill_id
    if op == "use_item" then
        item = fields.item
        if not valid_int32(item) then return nil, "invalid_item" end
    elseif op == "equip" then
        object_ref, destination_slot = fields.object_ref, fields.destination_slot
        if not valid_object_ref(object_ref) then return nil, "invalid_object_ref" end
        if not valid_destination_slot(destination_slot) then return nil, "invalid_destination_slot" end
    elseif op == "skill_up" then
        skill_id = fields.skill_id
        if not valid_int32(skill_id) then return nil, "invalid_skill_id" end
    end
    if op ~= "use_item" and fields.item ~= nil then return nil, "invalid_item" end
    if op ~= "equip" and (fields.object_ref ~= nil or fields.destination_slot ~= nil) then
        return nil, "invalid_fields"
    end
    if op ~= "skill_up" and fields.skill_id ~= nil then return nil, "invalid_fields" end
    local lease = fields.lease
    if op == "release_item" then
        if lease ~= nil and lease ~= "" and not valid_id(lease) then return nil, "invalid_lease" end
    elseif not valid_id(lease) then
        return nil, "invalid_lease"
    end
    local reason = fields.reason
    if reason ~= nil
        and (type(reason) ~= "string" or #reason > MAX_ID_BYTES or not reason:match("^[%w_.:%-]+$")) then
        return nil, "invalid_reason"
    end
    local memory = session_memory(context)
    if not memory then return nil, "state_unavailable" end
    local request_id = next_request_id(context, plugin_id, memory)
    if #request_id > MAX_ID_BYTES then return nil, "request_id_too_long" end
    local payload = {
        plugin = plugin_id,
        request_id = request_id,
        lease = lease or "",
        slot = slot,
        op = op,
        item = item,
        object_ref = object_ref,
        destination_slot = destination_slot,
        skill_id = skill_id,
        reason = reason,
    }
    local called, seq, publish_error = pcall(api.publish, "action.request", payload,
        {level = "urgent", ttl_ms = REQUEST_TTL_MS})
    if not called then return nil, "publish_failed:" .. tostring(seq) end
    if seq == nil then return nil, "publish_rejected:" .. tostring(publish_error) end
    return request_id, nil
end

return M
