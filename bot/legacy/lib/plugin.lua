-- Tick 插件包装：为独立插件会话提供生命周期、事件与意图/裁决协议。
-- 入口脚本按 tick 合同定义 main(context)，main 内调用 M.run(context, spec)。
-- 缺省回调安全跳过；回调抛出的错误不在这里捕获，交给 Runtime 结束插件会话，
-- 由公共插件主机按故障策略重启或禁用。
local events = require("legacy.lib.events")
local M = {}

local DEFAULT_INTENT_TTL_MS = 5000
local DECISION_TTL_MS = 2000
-- 意图默认 1s 重发一次：事件总线容量按未过期事件计数，逐 tick 发布会挤占批量上限。
local DEFAULT_INTENT_INTERVAL_MS = 1000

local function describe(spec, context)
    if type(spec.describe) ~= "function" then return {} end
    local ok, value = pcall(spec.describe, context)
    if ok and type(value) == "table" then return value end
    return {}
end

local function subscriptions(spec, meta)
    local list = type(meta.events) == "table" and meta.events or type(spec.events) == "table" and spec.events or nil
    local set = {}
    if list then
        for _, topic in ipairs(list) do
            if type(topic) == "string" and topic ~= "" then set[topic] = true end
        end
    end
    return set
end

local function plugin_id(spec, meta)
    local id = meta.id or spec.id or "plugin"
    if type(id) ~= "string" or id == "" or not id:match("^[%w_.:%-]+$") then return "plugin" end
    return id
end

local function decision_handler(spec, name)
    return type(spec[name]) == "function" and spec[name] or nil
end

-- 事件值只支持布尔/有限数字/字符串的浅层对象，动作槽列表因此编码为逗号
-- 分隔字符串；非法槽名直接丢弃，避免整条意图发布失败。
local function encode_slots(slots)
    if type(slots) ~= "table" then return nil end
    local names = {}
    for _, slot in ipairs(slots) do
        if type(slot) ~= "string" or not slot:match("^[%w_.:%-]+$") then return nil end
        names[#names + 1] = slot
    end
    if #names == 0 then return nil end
    return table.concat(names, ",")
end

-- 每 tick 发布的意图：spec.intents(context, meta) 可返回单意图或意图数组。
-- request_id 自动生成，包含插件 id/会话 tick/递增序号，保证会话内唯一。
local function publish_intents(context, spec, memory, api)
    if type(spec.intents) ~= "function" then return end
    local interval = tonumber(spec.intent_interval_ms) or DEFAULT_INTENT_INTERVAL_MS
    if interval < 0 then interval = 0 end
    local now = tonumber(context.tick and context.tick.time) or 0
    if memory.last_intent_at and now - memory.last_intent_at < interval / 1000 then return end
    local ok, listed = pcall(spec.intents, context, memory.meta)
    if not ok or listed == nil then
        memory.last_intent_error = "intents_failed"
        return
    end
    memory.last_intent_at = now
    local list = listed
    if type(listed) == "table" and listed[1] == nil and next(listed) ~= nil then list = { listed } end
    if type(list) ~= "table" then
        memory.last_intent_error = "intents_invalid"
        return
    end
    for _, item in ipairs(list) do
        if type(item) == "table" then
            memory.intent_seq = memory.intent_seq + 1
            local level = item.level or spec.level or "normal"
            if level ~= "normal" and level ~= "urgent" then level = "normal" end
            local intent = item.intent or spec.intent or "tick"
            if type(intent) ~= "string" or intent == "" or not intent:match("^[%w_.:%-]+$") then intent = "tick" end
            local rank = item.score or spec.score
            if type(rank) ~= "number" then rank = 0 end
            local request_id = item.request_id
                or ("plugin:" .. memory.id .. ":" .. tostring(context.tick and context.tick.index or 0)
                    .. ":" .. tostring(memory.intent_seq))
            local slots = item.slots or spec.slots
            local ttl_ms = item.ttl_ms or spec.ttl_ms
            local payload = {
                plugin = memory.id,
                request_id = request_id,
                level = level,
                intent = intent,
                score = rank,
                exclusive = (item.exclusive == true) or (spec.exclusive == true),
                preemptible = (item.preemptible ~= false) and (spec.preemptible ~= false),
                slots = encode_slots(slots),
                ttl_ms = ttl_ms,
            }
            local called, seq, error_reason = pcall(api.publish, "intent." .. level, payload,
                { level = level, ttl_ms = DECISION_TTL_MS })
            if not called then
                memory.last_intent_error = "publish_failed:" .. tostring(seq)
            elseif seq == nil then
                memory.last_intent_error = "publish_rejected:" .. tostring(error_reason)
            else
                memory.last_intent_error = nil
            end
        end
    end
end

-- Run one plugin tick. The wrapper owns the single event-bus consumer per
-- session: it polls once and dispatches subscribed topics to on_event,
-- decision.* to the arbitration callbacks, and the reserved
-- plugin.preempt/plugin.resume hooks to on_preempt/on_resume.
function M.run(context, spec)
    assert(type(context) == "table", "plugin context required")
    assert(type(spec) == "table", "plugin spec required")
    local state = context.state
    assert(type(state) == "table", "plugin state required")
    state.plugin = state.plugin or {}
    local memory = state.plugin
    if not memory.loaded then
        memory.meta = describe(spec, context)
        memory.subscriptions = subscriptions(spec, memory.meta)
        memory.id = plugin_id(spec, memory.meta)
        memory.intent_seq = 0
        memory.loaded = true
        if type(spec.load) == "function" then spec.load(context, memory.meta) end
    end
    local api = context.events
    if type(api) == "table" and type(api.poll) == "function" then
        local allowed = memory.subscriptions
        local batch, reason = events.drain(context, nil, function(event)
            local topic = event.topic
            if topic == "decision.grant" then
                local handler = decision_handler(spec, "on_grant")
                if handler then handler(context, event.value) end
            elseif topic == "decision.yield" then
                local handler = decision_handler(spec, "on_yield")
                if handler then handler(context, event.value) end
            elseif topic == "decision.preempt" then
                local handler = decision_handler(spec, "on_preempt")
                if handler then handler(context, event.value) end
            elseif topic == "decision.release" then
                local handler = decision_handler(spec, "on_release")
                if handler then handler(context, event.value) end
            elseif topic == "plugin.preempt" then
                if type(spec.on_preempt) == "function" then spec.on_preempt(context, event.value) end
            elseif topic == "plugin.resume" then
                if type(spec.on_resume) == "function" then spec.on_resume(context) end
            elseif topic == "action.result" then
                if type(spec.on_action_result) == "function" then
                    spec.on_action_result(context, event.value)
                end
            elseif allowed[topic] and type(spec.on_event) == "function" then
                spec.on_event(context, event)
            end
            return true
        end)
        if type(batch) ~= "table" then memory.last_event_error = reason or "poll_failed" end
    end
    if type(api) == "table" and type(api.publish) == "function" then
        publish_intents(context, spec, memory, api)
    end
    if type(spec.tick) == "function" then return spec.tick(context, memory.meta) end
    return "running"
end

-- 插件发布 intent.release，结束自己的普通/紧急/外部窗口。
function M.release(context, request_id)
    if type(context) ~= "table" or type(request_id) ~= "string" or request_id == "" then return false end
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return false end
    local published, seq = pcall(api.publish, "intent.release", { request_id = request_id },
        { level = "normal", ttl_ms = DECISION_TTL_MS })
    return published and seq ~= nil
end

return M
