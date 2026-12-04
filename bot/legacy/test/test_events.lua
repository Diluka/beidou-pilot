package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local events = require("legacy.lib.events")

local received = {}
local context = { events = { poll = function() return { events = {
    { seq = 1, topic = "a", level = "normal", source = "publisher", value = 1, published_ms = 0 },
    { seq = 2, topic = "b", level = "urgent", source = "publisher", value = "now", published_ms = 5 },
    { seq = 3, topic = "a", level = "normal", source = "publisher", value = 2, published_ms = 9 },
}, next = 3 } end } }

local function collect(event) received[#received + 1] = event; return true end

local result = assert(events.drain(context, { "a" }, collect))
assert(result.next == 3 and result.received == 3 and result.drained == 2, "topic filter result is projected")
assert(#received == 2 and received[1].seq == 1 and received[2].seq == 3 and received[1].topic == "a",
    "only requested topics reach the sink")

received = {}
result = assert(events.drain(context, {}, collect))
assert(result.drained == 3 and #received == 3, "an empty topic list drains every event")

received = {}
result = assert(events.drain(context, nil, collect))
assert(result.drained == 3, "nil topics drains every event")

local failure_context = { events = { poll = function() return nil, "poll_budget_exceeded" end } }
local value, reason = events.drain(failure_context, nil, collect)
assert(value == nil and reason == "poll_budget_exceeded", "poll failures are returned, not raised")

value, reason = events.drain({}, nil, collect)
assert(value == nil and reason == "events_unavailable", "missing event bus is reported")

value, reason = events.drain(context, "a", collect)
assert(value == nil and reason == "invalid_topics", "topics must be a list or nil")

value, reason = events.drain(context, { 1 }, collect)
assert(value == nil and reason == "invalid_topics", "topic entries must be strings")

value, reason = events.drain(context, nil, "notafunction")
assert(value == nil and reason == "invalid_sink", "sink must be a function")

value, reason = events.drain(context, nil, function() return false, "sink_rejected" end)
assert(value == nil and reason == "sink_rejected", "sink failures abort the drain with their reason")

print("event bus helper tests passed")
