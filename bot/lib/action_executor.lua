-- 动作代理执行器（T4.2c 切片 1）：主控会话消费 topic `action.request`，校验
-- 当前仲裁租约后在自己的会话提交 item 槽动作，实现 item 槽单一写者。
--
-- 拓扑：主控每 tick 只有一个事件总线 poll 入口（lib.arbiter），主控在
-- arbiter.set_consumer 注册的 consumer 链里先交给影子 consumer，未处理的事件
-- 再到这里。执行结果发布 `action.result` 供插件审计，并写 io 审计事件
-- `action/execute`；结果事件只是回执，不授予动作权限，真正的动作写者仍是主控。
--
-- 当前切片只代理 slot=item 的 use_item/release_item：use_item 必须持有当前
-- holder 或 urgent 租约；release_item 是安全放槽，不要求租约。其他槽位仍由各
-- 插件在自己的会话提交，后续切片再迁移。
local arbiter = require("lib.arbiter")
local io_module = require("lib.io")
local M = {}

local MAX_ID_BYTES = 128
local MAX_ITEM_ID = 2147483647
local RESULT_TTL_MS = 2000
local ALLOWED_SLOTS = {item = true}
local ALLOWED_OPS = {use_item = true, release_item = true}

local function valid_id(value)
    if type(value) ~= "string" then return false end
    local length = #value
    return length > 0 and length <= MAX_ID_BYTES and value:match("^[%w_.:%-]+$") ~= nil
end

-- 校验并执行一条请求，返回 accepted, reason。校验失败不触达 player。
local function execute(context, value)
    if not valid_id(value.plugin) or not valid_id(value.request_id) then
        return false, "invalid_request"
    end
    if not ALLOWED_SLOTS[value.slot] or not ALLOWED_OPS[value.op] then return false, "unknown_op" end
    local item
    if value.op == "use_item" then
        item = value.item
        if type(item) ~= "number" or item % 1 ~= 0 or item < 1 or item > MAX_ITEM_ID then
            return false, "invalid_request"
        end
        if not valid_id(value.lease) then return false, "invalid_request" end
    else
        if value.item ~= nil then return false, "invalid_request" end
        local lease = value.lease
        if lease ~= nil and type(lease) ~= "string" then return false, "invalid_request" end
        if type(lease) == "string" and lease ~= "" and not valid_id(lease) then
            return false, "invalid_request"
        end
    end
    if value.reason ~= nil then
        if type(value.reason) ~= "string" or #value.reason > MAX_ID_BYTES then return false, "invalid_request" end
    end
    local player = context.game and context.game.player
    if type(player) ~= "table" or type(player.use_item) ~= "function" then
        return false, "invalid_request"
    end
    if value.op == "use_item" then
        local allowed = arbiter.lease_valid(context, value.plugin, value.lease, value.slot)
        if not allowed then return false, "lease_invalid" end
    end
    local called, native_accept, native_reason = pcall(player.use_item, item)
    if not called then return false, "execute_failed" end
    if native_accept == false or native_accept == nil then
        return false, type(native_reason) == "string" and native_reason or "native_rejected"
    end
    return true, nil
end

-- 结果事件与 io 审计都只带浅层标量；非法请求可能没有可用的 plugin/request_id，
-- 缺失的字段直接省略，保证发布不会因为非法值类型失败。
local function emit_result(context, value, accepted, reason)
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return end
    local payload = {accepted = accepted == true, reason = reason}
    if type(value.plugin) == "string" then payload.plugin = value.plugin end
    if type(value.request_id) == "string" then payload.request_id = value.request_id end
    if type(value.slot) == "string" then payload.slot = value.slot end
    if type(value.op) == "string" then payload.op = value.op end
    pcall(api.publish, "action.result", payload, {level = "normal", ttl_ms = RESULT_TTL_MS})
end

local function audit(context, value, accepted, reason)
    local payload = {accepted = accepted == true, reason = reason}
    if type(value.plugin) == "string" then payload.plugin = value.plugin end
    if type(value.request_id) == "string" then payload.request_id = value.request_id end
    if type(value.lease) == "string" then payload.lease = value.lease end
    if type(value.slot) == "string" then payload.slot = value.slot end
    if type(value.op) == "string" then payload.op = value.op end
    if type(value.item) == "number" then payload.item = value.item end
    pcall(io_module.event, context, "action/execute", payload)
end

-- 处理 action.request；返回 true 表示本 consumer 已处理该事件，false 交给
-- 主控的其他消费者或审计。
function M.consumer(context, event)
    if type(event) ~= "table" or event.topic ~= "action.request" then return false end
    local value = event.value
    local accepted, reason
    if type(value) == "table" then
        accepted, reason = execute(context, value)
    else
        accepted, reason = false, "invalid_request"
    end
    emit_result(context, type(value) == "table" and value or {}, accepted, reason)
    audit(context, type(value) == "table" and value or {}, accepted, reason)
    return true
end

return M
