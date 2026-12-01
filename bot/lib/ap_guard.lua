local template_data = require("skill_templates")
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
    for _, field in ipairs(stat_fields) do
        local current = character[field]
        if type(current) ~= "number" then return nil end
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
        if observed == true then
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
            and character.job == unknown.job and allocation_observed(unknown, character) == true then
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

    ctx.game.player.stop("owned")
    local ok, reason = auto_ap()
    if not ok then
        return {status = "fault", block_dynamic = false, reason = reason or "auto_ap_rejected"}
    end

    memory.pending = {
        ap = ap,
        stats = stats,
        character_id = character.id,
        job = character.job,
        scene_generation = world.scene_generation,
        requested_at = now,
    }
    return {status = "claiming", block_dynamic = true, reason = reason or "auto_ap_requested",
        action_owned = true}
end

return M
