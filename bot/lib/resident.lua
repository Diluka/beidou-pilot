local scheduler_module = require("lib.scheduler")
local sustain = require("lib.sustain")
local equipment = require("lib.equipment")
local ap_guard = require("lib.ap_guard")
local skill_allocator = require("lib.skill_allocator")
local M = {}

local function stops_lower_priority(result)
    return result.block_dynamic or result.status == "fault" or result.status == "unknown"
end

local function sustain_step(ctx, world)
    local handled, reason, action_submitted = sustain.step(ctx, world)
    if handled then
        return {status = "claiming", block_dynamic = true, reason = reason,
            action_submitted = action_submitted == true}
    end
    if reason and reason ~= "not_implemented" then
        return {status = "fault", block_dynamic = false, reason = reason}
    end
    return {status = "idle", block_dynamic = false, reason = reason}
end

function M.step(ctx, world)
    local state = ctx.state
    state.resident_scheduler = state.resident_scheduler or scheduler_module.new()
    local scheduler = state.resident_scheduler
    local now = world.now or 0

    local result = scheduler_module.run(scheduler, "sustain", now, 0.2, 0.2, function()
        return sustain_step(ctx, world)
    end)
    result.module = "sustain"
    if stops_lower_priority(result) then return result end
    local last_result = result
    local equipment_terminal

    local config = state.bot and state.bot.config or {}
    if config.resident_equipment_enabled ~= 0 then
        result = scheduler_module.run(scheduler, "equipment", now, 1, 0.2, function()
            return equipment.step(ctx, world)
        end)
        result.module = "equipment"
        if result.block_dynamic then return result end
        if result.status == "fault" or result.status == "unknown" then
            equipment_terminal = result
        else
            last_result = result
        end
    end

    if config.resident_ap_enabled ~= 0 then
        result = scheduler_module.run(scheduler, "ap", now, 1, 0.2, function()
            return ap_guard.step(ctx, world)
        end)
        result.module = "ap"
        if stops_lower_priority(result) then return result end
        last_result = result
    end

    if config.resident_sp_enabled ~= 0 then
        result = scheduler_module.run(scheduler, "sp", now, 1, 0.2, function()
            return skill_allocator.step(ctx, world)
        end)
        result.module = "sp"
        if stops_lower_priority(result) then return result end
        last_result = result
    end

    return equipment_terminal or last_result
end

return M
