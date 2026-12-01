local template_data = require("skill_templates")
local receipt = require("lib.growth_receipt")
local M = {}
local stat_fields = {"strength", "dexterity", "intelligence", "luck"}

local function idle(reason)
    return {status = "idle", block_dynamic = false, reason = reason}
end

local function stat_snapshot(character)
    local snapshot = {}
    for _, field in ipairs(stat_fields) do
        if type(character[field]) ~= "number" then return nil end
        snapshot[field] = character[field]
    end
    return snapshot
end

local function allocation_observed(pending, character)
    local gain = 0
    if type(pending.stats) ~= "table" or type(pending.ap) ~= "number" then return nil end
    for _, field in ipairs(stat_fields) do
        local current = character[field]
        if type(current) ~= "number" or type(pending.stats[field]) ~= "number" then return nil end
        local delta = current - pending.stats[field]
        if delta < 0 then return false end
        gain = gain + delta
    end
    return gain >= pending.ap and true or nil
end

function M.step(ctx, world, observe_only)
    local state = ctx.state
    state.ap_guard = state.ap_guard or {}
    local memory = state.ap_guard
    local character = world.character
    local now = world.now or 0
    local function confirm(candidate)
        if state.growth_receipt_path then
            local spent = type(character.ap) == "number" and character.ap < candidate.ap
            local levelled = type(candidate.character_level) == "number" and type(character.level) == "number"
                and character.level > candidate.character_level
            if not spent and not levelled then return false end
            local cleared = receipt.clear(state.growth_receipt_path)
            if not cleared then return false end
        end
        return true
    end
    local pending = memory.pending
    if pending then
        local identity_changed = character and (
            (character.id ~= nil and character.id ~= pending.character_id)
            or (character.job ~= nil and character.job ~= pending.job))
        local scene_changed = world.scene_generation ~= nil
            and world.scene_generation ~= pending.scene_generation
        if identity_changed or scene_changed then
            ctx.game.player.stop("owned")
            memory.unknown, memory.pending = pending, nil
            return {status = "unknown", block_dynamic = false, reason = "ap_context_changed"}
        end
        local observed
        if world.ready == true and character then observed = allocation_observed(pending, character) end
        if observed == true and confirm(pending) then
            ctx.game.player.stop("owned")
            memory.pending = nil
            return idle("ap_confirmed")
        end
        if observed == false or now - pending.requested_at >= 2 then
            ctx.game.player.stop("owned")
            memory.unknown, memory.pending = pending, nil
            return {status = "unknown", block_dynamic = false,
                reason = observed == false and "ap_attribute_mismatch" or "auto_ap_unknown"}
        end
        return {status = "waiting", block_dynamic = true, reason = "ap_confirmation_pending"}
    end

    if memory.unknown then
        local unknown = memory.unknown
        if world.ready == true and character and character.id == unknown.character_id
            and character.job == unknown.job and allocation_observed(unknown, character) == true
            and confirm(unknown) then
            memory.unknown = nil
        else
            return {status = "unknown", block_dynamic = false, reason = "auto_ap_unknown"}
        end
    end

    if observe_only then return idle("admission_unavailable") end
    if world.ready ~= true then return idle("world_unavailable") end
    if not character then return idle("character_unavailable") end
    local ap = character.ap
    if type(ap) ~= "number" then return idle("ap_unavailable") end
    if ap <= 0 then return idle("ap_empty") end
    if not template_data.adventurer_jobs[character.job] then return idle("job_unsupported") end
    local stats = stat_snapshot(character)
    if not stats then return idle("attributes_unavailable") end

    local auto_ap = ctx.game.player and ctx.game.player.auto_ap
    if type(auto_ap) ~= "function" then return idle("auto_ap_unsupported") end

    local candidate = {
        ap = ap,
        stats = stats,
        character_level = character.level,
        character_id = character.id,
        job = character.job,
        scene_generation = world.scene_generation,
        requested_at = now,
    }
    if state.growth_receipt_path then
        local saved, reason = receipt.record(state.growth_receipt_path, candidate)
        if not saved then return {status = "fault", reason = reason} end
    end
    ctx.game.player.stop("owned")
    local ok, reason = auto_ap()
    if not ok then
        if state.growth_receipt_path and (not receipt.rejected(reason) or not receipt.clear(state.growth_receipt_path)) then
            memory.unknown = candidate
            return {status = "unknown", block_dynamic = false, reason = reason or "auto_ap_unknown"}
        end
        return {status = "fault", block_dynamic = false, reason = reason or "auto_ap_rejected"}
    end
    memory.pending = candidate
    return {status = "claiming", block_dynamic = true, reason = reason or "auto_ap_requested",
        action_owned = true}
end

return M
