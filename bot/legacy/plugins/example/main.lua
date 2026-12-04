-- 插件入口示例：演示 lib.plugin 的生命周期与事件回调。
-- 在 bot/legacy/plugins.conf 中启用 plugin.example.enabled=1 后由主控加载；
-- 默认清单不启用，保持旧主控行为不变。
local plugin = require("legacy.lib.plugin")

local spec = {
    events = {},
    describe = function()
        return {id = "example", events = {}}
    end,
    load = function(context, meta)
        context.state.plugin_example = {label = meta.id or "example", ticks = 0}
    end,
    tick = function(context)
        local example = context.state.plugin_example
        example.ticks = example.ticks + 1
        return "running"
    end,
    on_event = function(context, event)
        context.state.plugin_example.last_topic = event.topic
    end,
    on_preempt = function(context, reason)
        context.state.plugin_example.preempted = reason or true
    end,
    on_resume = function(context)
        context.state.plugin_example.preempted = nil
    end,
}

function main(context)
    return plugin.run(context, spec)
end
