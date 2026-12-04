package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local plugin = require("legacy.lib.plugin")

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


-- 意图事件值必须是事件总线可编码的浅层标量：动作槽表编码为逗号分隔字符串，
-- 发布失败的 seq 必须通过 last_intent_error 暴露，而不是静默当作成功。
local wired = {}
local scalar_bus = {
    publish = function(topic, value, options)
        for key, field in pairs(value) do
            assert(type(field) == "boolean" or type(field) == "number" or type(field) == "string",
                "intent payload field must be scalar: " .. tostring(key))
        end
        wired[#wired + 1] = { topic = topic, value = value, options = options }
        return #wired
    end,
    poll = function() return { events = {}, next = 0 } end,
}
local slot_context = { state = {}, events = scalar_bus }
local slot_spec = {
    intents = function()
        return { level = "normal", intent = "hunt", slots = { "move_x", "attack" } }
    end,
    tick = function() return "running" end,
}
assert(plugin.run(slot_context, slot_spec) == "running")
assert(#wired == 1 and wired[1].topic == "intent.normal", "declared intent must be published")
assert(wired[1].value.slots == "move_x,attack", "slots must be encoded as a comma separated string")

local rejected_context = {
    state = {},
    events = {
        publish = function() return nil, "invalid_value" end,
        poll = function() return { events = {}, next = 0 } end,
    },
}
local rejected_spec = {
    intent_interval_ms = 0,
    intents = function() return { intent = "hunt" } end,
    tick = function() return "running" end,
}
assert(plugin.run(rejected_context, rejected_spec) == "running")
assert(rejected_context.state.plugin.last_intent_error == "publish_rejected:invalid_value",
    "rejected intent publishes must be visible as last_intent_error")

print("plugin wrapper tests passed")
