-- 动作代理执行器（T4.2c）：主控会话消费 topic `action.request`，校验当前仲裁
-- 租约后在自己的会话提交对应动作槽，实现动作槽单一写者。
--
-- 拓扑：主控每 tick 只有一个事件总线 poll 入口（lib.arbiter），主控在
-- arbiter.set_consumer 注册的 consumer 链里依次交给影子 consumer、动作执行器和
-- 外部意图入口。执行结果发布 `action.result` 供插件审计，并写 io 审计事件
-- `action/execute`；结果事件只是回执，不授予动作权限，真正的动作写者仍是主控。
--
-- 已代理：item（use_item/release_item，切片 1）、equip/auto_ap/skill_up（养成
-- 最终事务，切片 2）。use_item 与三个事务动作必须持有当前 holder 或 urgent 的
-- 同名槽租约；release_item 是安全放槽，不要求租约。逐帧行为槽仍由租约持有者
-- 在自己的会话提交，后续切片不迁移（见 docs/BOT_FRAMEWORK.md §9.3.4）。
local arbiter = require("lib.arbiter")
local io_module = require("lib.io")
local M = {}

local MAX_ID_BYTES = 128
local MAX_INT32 = 2147483647
local MAX_OBJECT_REF_BYTES = 256
local MIN_DESTINATION_SLOT = -51
local MAX_DESTINATION_SLOT = -1
local RESULT_TTL_MS = 2000
-- op -> 必须匹配的动作槽；主控不信任请求里的槽位声明。
local OPS = {
    use_item = "item",
    release_item = "item",
    equip = "equip",
    auto_ap = "auto_ap",
    skill_up = "skill_up",
}
local OP_FIELDS = {
    use_item = {item = true},
    release_item = {},
    equip = {object_ref = true, destination_slot = true},
    auto_ap = {},
    skill_up = {skill_id = true},
}
local BASE_FIELDS = {plugin = true, request_id = true, lease = true, slot = true, op = true, reason = true}
-- 执行各 op 需要的主控会话原生能力；缺失时拒绝，不执行。
local PLAYER_API = {
    use_item = "use_item",
    release_item = "use_item",
    equip = "equip",
    auto_ap = "auto_ap",
    skill_up = "skill_up",
}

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

-- 事件值来自跨会话总线：字段集合与类型都在这里一次性校验，未知字段直接拒绝。
local function valid_fields(value)
    local allowed = OP_FIELDS[value.op]
    if not allowed then return false end
    for key in pairs(value) do
        if not BASE_FIELDS[key] and not allowed[key] then return false end
    end
    return true
end

local function valid_arguments(value)
    if value.op == "use_item" then return valid_int32(value.item) end
    if value.op == "release_item" then return true end
    if value.op == "equip" then
        return valid_object_ref(value.object_ref) and valid_destination_slot(value.destination_slot)
    end
    if value.op == "skill_up" then return valid_int32(value.skill_id) end
    return true
end

local function valid_lease(value)
    if value.op == "release_item" then
        local lease = value.lease
        return lease == nil or lease == "" or valid_id(lease)
    end
    return valid_id(value.lease)
end

-- 校验并执行一条请求，返回 accepted, reason。校验失败不触达 player。
local function execute(context, value)
    if not valid_id(value.plugin) or not valid_id(value.request_id) then
        return false, "invalid_request"
    end
    if not OPS[value.op] or OPS[value.op] ~= value.slot then return false, "unknown_op" end
    if not valid_fields(value) or not valid_arguments(value) or not valid_lease(value) then
        return false, "invalid_request"
    end
    if value.reason ~= nil
        and (type(value.reason) ~= "string" or #value.reason > MAX_ID_BYTES) then
        return false, "invalid_request"
    end
    local player = context.game and context.game.player
    local api_name = PLAYER_API[value.op]
    if type(player) ~= "table" or type(player[api_name]) ~= "function" then
        return false, "invalid_request"
    end
    if value.op ~= "release_item"
        and not arbiter.lease_valid(context, value.plugin, value.lease, value.slot) then
        return false, "lease_invalid"
    end
    local called, native_accept, native_reason
    if value.op == "equip" then
        called, native_accept, native_reason = pcall(player.equip, value.object_ref, value.destination_slot)
    elseif value.op == "auto_ap" then
        called, native_accept, native_reason = pcall(player.auto_ap)
    elseif value.op == "skill_up" then
        called, native_accept, native_reason = pcall(player.skill_up, value.skill_id)
    else
        called, native_accept, native_reason = pcall(player.use_item, value.item)
    end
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
    if type(value.skill_id) == "number" then payload.skill_id = value.skill_id end
    if type(value.destination_slot) == "number" then payload.destination_slot = value.destination_slot end
    pcall(io_module.event, context, "action/execute", payload)
end

local QUEUE_KEY = "action_executor"

local function queue(context)
    local state = context.state
    if type(state) ~= "table" then return nil end
    local memory = state[QUEUE_KEY]
    if type(memory) ~= "table" then
        memory = {pending = {}}
        state[QUEUE_KEY] = memory
    end
    return memory
end

-- 处理 action.request：只排队，不在这里提交。主控在同一 tick 的清理逻辑里会调用
-- player.stop("owned")，它会清掉主控会话刚写入的动作草稿；因此代理动作必须等所有
-- 停止/清理结束后由 main 调用 M.flush 统一执行（同一回调、动作仍只由主控提交）。
-- 返回 true 表示本 consumer 已接管该事件，false 交给主控的其他消费者或审计。
function M.consumer(context, event)
    if type(event) ~= "table" or event.topic ~= "action.request" then return false end
    local memory = queue(context)
    if not memory then return false end
    memory.pending[#memory.pending + 1] = type(event.value) == "table" and event.value or {}
    return true
end

-- 执行本 tick 排队的动作请求并发布 action.result 与 io 审计。由 main 在 tick 收尾
-- （所有 player.stop 清理之后）调用；返回 true，内部不抛异常。
function M.flush(context)
    local memory = queue(context)
    if not memory or #memory.pending == 0 then return true end
    local pending = memory.pending
    memory.pending = {}
    for _, value in ipairs(pending) do
        local accepted, reason = execute(context, value)
        emit_result(context, value, accepted, reason)
        audit(context, value, accepted, reason)
    end
    return true
end

return M
