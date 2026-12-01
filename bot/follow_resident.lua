-- @tick.gear 2
-- @tick.budget_ms 1000
-- @tick.overrun skip
local resident = require("lib.follow_resident")

function main(context)
    return resident.main(context)
end
