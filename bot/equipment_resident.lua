-- @tick.gear 1
-- @tick.budget_ms 250
-- @tick.overrun skip
local growth_arbiter = require("lib.growth_arbiter")
local plugin = require("lib.plugin")
local runner = require("lib.growth_resident")

local function tick(context)
    return runner.main(context, "equipment")
end

local spec = growth_arbiter.spec("equipment", {"equip", "move"}, tick)

function main(context)
    return plugin.run(context, spec)
end
