local resident = require("lib.field_resident")
local follow = require("lib.follow_phase")
local M = {}

function M.main(context)
    return resident.entry(context, "follow", follow.step)
end

return M
