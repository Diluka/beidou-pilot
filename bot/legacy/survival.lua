-- @tick.gear 1
-- @tick.budget_ms 250
-- @tick.overrun skip
-- The runtime recognizes this sidecar by its sole direct package dependency.
local survival = require("legacy.lib.survival")

function main(context)
    return survival.step(context)
end
