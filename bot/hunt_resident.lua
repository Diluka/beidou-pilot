-- @tick.gear 3
-- @tick.budget_ms 1000
-- @tick.overrun skip
local behavior_arbiter = require("lib.behavior_arbiter")
local plugin = require("lib.plugin")
local resident = require("lib.hunt_resident")

local spec = behavior_arbiter.spec("hunt", {"move", "skill", "pickup"}, 0.6, resident.main)

function main(context)
    return plugin.run(context, spec)
end
