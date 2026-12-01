local resident = require("lib.field_resident")
local phase = require("lib.hunt_phase")
local combat = require("lib.combat")
local loot = require("lib.loot")
local M = {}

local function run(frame, world, ensure_mover)
    local state = frame.state
    local report = {}
    local function abort_sweep()
        if state.mover and state.mover.loot and state.mover.loot.sweep then
            loot.step(frame, world, {sweep_abort = true}, state.mover)
        end
    end
    local function cancel_combat()
        if state.combat or state.idle_guard and state.idle_guard.action == "combat" then
            combat.step(frame, world, nil, state.mover)
        end
    end
    local function metric(kind, subject, fields)
        if kind == "target" then report.target_id = subject and subject.object_id
        elseif kind == "event" and subject == "stuck" then
            state.stuck_revision = (state.stuck_revision or 0) + 1
            state.stuck_platform = fields.platform
        end
    end
    report.heat_target_id = phase.step(frame, world, ensure_mover, abort_sweep, cancel_combat, metric)
    report.stuck_revision, report.stuck_platform = state.stuck_revision, state.stuck_platform
    return report
end

function M.main(context)
    return resident.entry(context, "hunt", run)
end

return M
