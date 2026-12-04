-- @tick.gear 2
-- @tick.budget_ms 1000
-- @tick.overrun skip
local behavior_arbiter = require("legacy.lib.behavior_arbiter")
local plugin = require("legacy.lib.plugin")
local resident = require("legacy.lib.follow_resident")

local spec = behavior_arbiter.spec("follow", {"move", "skill", "pickup"}, 0.7, resident.main)

function main(context)
    return plugin.run(context, spec)
end
