local resident = require("lib.field_resident")
local follow = require("lib.follow_phase")
local crossmap = require("lib.follow_crossmap")
local M = {}

local hooks = {
    leave = function(context, phase)
        context.state.follow_handoff = crossmap.pause(phase)
    end,
    before_terrain = function(frame, world, memory)
        local handoff = memory.follow_handoff
        if handoff then
            if not crossmap.resume(frame.state, handoff, world, frame.tick.time) then return true end
            memory.follow_handoff = nil
        end
        return crossmap.step(frame, world)
    end,
}

function M.main(context)
    return resident.entry(context, "follow", follow.step, hooks)
end

return M
