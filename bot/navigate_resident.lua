-- @tick.budget_ms 1000
-- @tick.overrun skip
local resident = require("lib.navigate_resident")
function main(context)
    local active, status = resident.main(context)
    local retire = context.shared.read("bot.behavior_retire")
    local primary = retire and context.shared.read("bot.primary_goal")
    if primary and primary.session_id == "resident-primary-goal" and primary.value.kind == "supply"
        and primary.value.controller_session_id == retire.session_id and retire.value.navigate == context.tick.script_id then
        local self = context.tick.session_status(context.tick.script_id)
        local request = context.state.navigate_request
        if not active and self and self.control_released == true and not (request and request.receipt) then
            return "done", "supply_handoff"
        end
    end
    return active, status
end
