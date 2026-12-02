-- @tick.budget_ms 1000
-- @tick.overrun skip
local behavior_arbiter = require("lib.behavior_arbiter")
local plugin = require("lib.plugin")
local resident = require("lib.navigate_resident")

local function tick(context)
    local active, status = resident.main(context)
    local retire = context.shared.read("bot.behavior_retire")
    local primary = retire and context.shared.read("bot.primary_goal")
    if primary and primary.session_id == "resident-primary-goal" and primary.value.kind == "supply"
        and primary.value.controller_session_id == retire.session_id and retire.value.navigate == context.tick.script_id then
        local self = context.tick.session_status(context.tick.script_id)
        local portal_pending = type(status) == "table" and status.kind == "portal_pending"
        if not active and self and self.control_released == true and not portal_pending then
            return "done", "supply_handoff"
        end
    end
    return active, status
end

local spec = behavior_arbiter.spec("navigate", {"move"}, 0.8, tick)

function main(context)
    return plugin.run(context, spec)
end
