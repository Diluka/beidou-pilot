-- @tick.gear 1
-- @tick.budget_ms 250
-- @tick.overrun skip
local growth_arbiter = require("lib.growth_arbiter")
local plugin = require("lib.plugin")
local runner = require("lib.growth_resident")

local function tick(context)
    return runner.main(context, "sp")
end

local spec = growth_arbiter.spec("sp", {"skill_up"}, tick)

function main(context)
    return plugin.run(context, spec)
end
