-- Tick 插件包装：为独立插件会话提供生命周期与事件分发。
-- 入口脚本按 tick 合同定义 main(context)，main 内调用 M.run(context, spec)。
-- 缺省回调安全跳过；回调抛出的错误不在这里捕获，交给 Runtime 结束插件会话，
-- 由公共插件主机按故障策略重启或禁用。
local events = require("lib.events")
local M = {}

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

-- Run one plugin tick. The wrapper owns the single event-bus consumer per
-- session: it polls once and dispatches subscribed topics to on_event plus the
-- reserved plugin.preempt/plugin.resume hooks to on_preempt/on_resume.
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
        memory.loaded = true
        if type(spec.load) == "function" then spec.load(context, memory.meta) end
    end
    local api = context.events
    if type(api) == "table" and type(api.poll) == "function" then
        local allowed = memory.subscriptions
        local batch, reason = events.drain(context, nil, function(event)
            local topic = event.topic
            if topic == "plugin.preempt" then
                if type(spec.on_preempt) == "function" then spec.on_preempt(context, event.value) end
            elseif topic == "plugin.resume" then
                if type(spec.on_resume) == "function" then spec.on_resume(context) end
            elseif allowed[topic] and type(spec.on_event) == "function" then
                spec.on_event(context, event)
            end
            return true
        end)
        if type(batch) ~= "table" then memory.last_event_error = reason or "poll_failed" end
    end
    if type(spec.tick) == "function" then return spec.tick(context, memory.meta) end
    return "running"
end

return M
