local resident = require("lib.field_resident")
local follow = require("lib.follow_phase")
local crossmap = require("lib.follow_crossmap")
local portal = require("lib.behavior_portal")
local M = {}

local hooks = {
    leave = function(context, phase)
        local receipt = context.state.portal_receipt
        context.state.follow_handoff = crossmap.pause(phase, receipt and receipt.character_id)
    end,
    before_terrain = function(frame, world, memory)
        local handoff = memory.follow_handoff
        if handoff then
            if not crossmap.resume(frame.state, handoff, world, frame.tick.time) then return true end
            memory.follow_handoff = nil
        end
        local handled = crossmap.step(frame, world)
        local phase = frame.state
        portal.record(frame, memory, phase.follow_crossmap and phase.follow_crossmap.travel,
            phase.controller, phase.request_id)
        return handled
    end,
}

function M.main(context)
    local active, status = resident.entry(context, "follow", follow.step, hooks)
    if active == "done" then return active, status end
    return active, portal.reason(context, status)
end

return M
