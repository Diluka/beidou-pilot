local scheduler_module = require("lib.scheduler")
local signal = require("lib.survival_signal")
local sustain = require("lib.sustain")
local M = {}

local function disposition(context, world)
    local handled, reason, action_owned = sustain.step(context, world)
    return {
        status = handled and "protecting" or "waiting",
        block_dynamic = false,
        reason = reason,
        action_owned = action_owned == true,
    }
end

function M.step(context)
    local state = context.state
    state.bot_root = state.bot_root or "/work/bot"
    state.survival_scheduler = state.survival_scheduler or scheduler_module.new()
    local now = context.tick.time
    local character = context.game.character
    local inventory = context.game.inventory
    local observed = {
        now = now,
        character = character and {
            hp = character.hp,
            max_hp = character.max_hp,
            mp = character.mp,
            max_mp = character.max_mp,
        } or nil,
        inventory = inventory and inventory.status == "ok" and inventory.items or nil,
    }
    local unsafe = not observed.character or observed.character.hp == nil or observed.character.hp == 0
        or observed.character.max_hp == nil or observed.character.max_hp <= 0 or observed.character.mp == nil
        or observed.character.max_mp == nil or observed.character.max_mp <= 0 or not observed.inventory
    local slot = state.survival_scheduler.slots.sustain
    if unsafe and slot then slot.next_run_at = nil end
    local result, ran = scheduler_module.run(state.survival_scheduler, "sustain", now, 0.2, 0.2, function()
        local world = context.game.world
        local map_id = world and world.ready == true and world.map_id or nil
        local handed_off, handoff_error = signal.consume(state.bot_root, context.tick.script_id, map_id)
        if handed_off then
            context.game.player.stop("owned")
            return {status = "done", reason = "supply_handoff"}
        end
        if handoff_error then
            if state.handoff_error ~= handoff_error or not state.handoff_error_at
                or now - state.handoff_error_at >= 10 then
                state.handoff_error, state.handoff_error_at = handoff_error, now
                context.game.log("survival/handoff: " .. tostring(handoff_error))
            end
        else
            state.handoff_error, state.handoff_error_at = nil, nil
        end
        return disposition(context, observed)
    end)
    if result.status == "done" then return "done", result.reason end
    if result.reason and ran then return result.status, result.reason end
    return result.status
end

return M
