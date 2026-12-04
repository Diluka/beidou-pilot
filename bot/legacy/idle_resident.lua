-- @tick.budget_ms 1000
-- @tick.overrun skip
local behavior_arbiter = require("legacy.lib.behavior_arbiter")
local plugin = require("legacy.lib.plugin")
local resident = require("legacy.lib.idle_resident")

local function tick(context)
    local active, status = resident.main(context)
    -- R1c：不再依赖 bot.primary_goal 委派；主控在补给交接时发布 bot.behavior_retire
    -- 指向本会话，会话确认放键后以 done 结束，供主控完成 handoff 排空。
    local retire = context.shared.read("bot.behavior_retire")
    if type(retire) == "table" and type(retire.value) == "table"
        and retire.value.idle == context.tick.script_id then
        local self = context.tick.session_status(context.tick.script_id)
        if not active and self and self.control_released == true then return "done", "supply_handoff" end
    end
    return active, status
end

local spec = behavior_arbiter.spec("idle", {"move", "skill", "pickup"}, 0.5, tick)

function main(context)
    return plugin.run(context, spec)
end
