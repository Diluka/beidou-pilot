-- @tick.gear 3
-- @tick.budget_ms 1000
-- @tick.overrun skip
local resident = require("lib.hunt_resident")

function main(context)
    return resident.main(context)
end
