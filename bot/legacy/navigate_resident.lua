-- @tick.budget_ms 1000
-- @tick.overrun skip
-- T4.3 R1e-2：navigate 会话按 bot.navigate_request 自主激活并自行发布租约，
-- 不再等待主控 goal 委派；结果按请求 id 发布 bot.navigate_result。
local behavior_arbiter = require("legacy.lib.behavior_arbiter")
local plugin = require("legacy.lib.plugin")
local resident = require("legacy.lib.navigate_resident")

local spec = behavior_arbiter.spec("navigate", {"move"}, 0.8, resident.main)

function main(context)
    return plugin.run(context, spec)
end
