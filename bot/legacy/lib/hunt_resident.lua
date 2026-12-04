local resident = require("legacy.lib.field_resident")
local phase = require("legacy.lib.hunt_phase")
local combat = require("legacy.lib.combat")
local loot = require("legacy.lib.loot")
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

-- T4.3 R1d：hunt 会话自主激活，激活条件由 controller_state 投影给出，不再等待
-- 主控 goal 委派；主控只读取本会话发布的 bot.field.hunt 投影做指标与热力采样。
function M.main(context)
    return resident.autonomous_entry(context, "hunt", run)
end

return M
