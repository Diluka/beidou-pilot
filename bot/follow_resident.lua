-- @tick.gear 2
-- @tick.budget_ms 1000
-- @tick.overrun skip
local behavior_arbiter = require("lib.behavior_arbiter")
local plugin = require("lib.plugin")
local resident = require("lib.follow_resident")

local spec = behavior_arbiter.spec("follow", {"move", "skill", "pickup"}, 0.7, resident.main)

function main(context)
    return plugin.run(context, spec)
end
