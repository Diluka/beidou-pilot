-- @tick.gear 1
-- @tick.budget_ms 250
-- @tick.overrun skip
local runner = require("lib.growth_resident")

function main(context)
    return runner.main(context, "equipment")
end
