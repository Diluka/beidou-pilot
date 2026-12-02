-- Shared event-bus helpers for tick plugins.
-- Pure Lua: poll one batch from context.events, filter by topic and forward to
-- an optional sink. The default sink appends to events.jsonl through lib.io so
-- plugins that only audit events do not duplicate JSON writing.
local M = {}

local function default_sink(context)
    local ok, io_module = pcall(require, "lib.io")
    if not ok or type(io_module) ~= "table" or type(io_module.event) ~= "function" then
        return nil, "event_log_unavailable"
    end
    return function(event)
        return io_module.event(context, "event", {
            seq = event.seq,
            topic = event.topic,
            source = event.source,
            level = event.level,
            value = event.value,
        })
    end
end

function M.drain(context, topics, sink)
    local api = context and context.events
    if type(api) ~= "table" or type(api.poll) ~= "function" then return nil, "events_unavailable" end
    if topics ~= nil and type(topics) ~= "table" then return nil, "invalid_topics" end
    local batch, reason = api.poll()
    if type(batch) ~= "table" then return nil, reason or "poll_failed" end
    local events = batch.events or {}
    if type(events) ~= "table" then return nil, "invalid_poll_result" end
    local write = sink
    if write == nil then
        local default, default_reason = default_sink(context)
        if not default then return nil, default_reason end
        write = default
    elseif type(write) ~= "function" then
        return nil, "invalid_sink"
    end
    local allowed
    if topics ~= nil and next(topics) ~= nil then
        allowed = {}
        for _, topic in ipairs(topics) do
            if type(topic) ~= "string" then return nil, "invalid_topics" end
            allowed[topic] = true
        end
    end
    local swept = {}
    for _, event in ipairs(events) do
        if allowed == nil or allowed[event.topic] then
            local ok, write_reason = write(event)
            if ok == false then return nil, write_reason or "sink_failed" end
            swept[#swept + 1] = event
        end
    end
    return { next = batch.next, events = swept, drained = #swept, received = #events }
end

return M
