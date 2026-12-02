package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local plugin = require("lib.plugin")

local dispatched, preempted, resumed, ticks, loads = {}, 0, 0, 0, 0
local spec = {
    events = { "world.changed" },
    describe = function()
        return { id = "demo", events = { "world.changed" } }
    end,
    load = function(_, meta)
        loads = loads + 1
        assert(meta.id == "demo")
    end,
    tick = function()
        ticks = ticks + 1
        return "waiting", "demo"
    end,
    on_event = function(_, event)
        dispatched[#dispatched + 1] = event.topic
    end,
    on_preempt = function(_, reason)
        preempted = preempted + 1
        assert(reason == "hunt")
    end,
    on_resume = function()
        resumed = resumed + 1
    end,
}

local batches = {
    {
        events = {
            { seq = 1, topic = "world.changed", level = "normal", source = "s", value = 1, published_ms = 0 },
            { seq = 2, topic = "ignored.topic", level = "normal", source = "s", value = 2, published_ms = 0 },
            { seq = 3, topic = "plugin.preempt", level = "urgent", source = "s", value = "hunt", published_ms = 0 },
            { seq = 4, topic = "plugin.resume", level = "normal", source = "s", value = true, published_ms = 0 },
        },
        next = 4,
    },
    { events = {}, next = 4 },
}
local polls = 0
local context = {
    state = {},
    events = {
        poll = function()
            polls = polls + 1
            return batches[polls] or { events = {}, next = 4 }
        end,
    },
}

local status, reason = plugin.run(context, spec)
assert(status == "waiting" and reason == "demo", "tick result is projected")
assert(loads == 1 and ticks == 1, "load runs once and tick runs each call")
assert(#dispatched == 1 and dispatched[1] == "world.changed", "only subscribed topics reach on_event")
assert(preempted == 1 and resumed == 1, "preempt/resume hooks receive reserved topics")

local second = plugin.run(context, spec)
assert(second == "waiting" and ticks == 2 and loads == 1, "load is not repeated on later ticks")

local minimal = {
    state = {},
    events = { poll = function() return { events = {}, next = 0 } end },
}
assert(plugin.run(minimal, {}) == "running", "missing optional callbacks are skipped")

print("plugin wrapper tests passed")
