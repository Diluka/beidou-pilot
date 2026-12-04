local M = {}

local minimum_saved_maps = 1
local policies = {
    {source_map = 100030000, item_id = 2030004, target_map = 100000000, saved_maps_lower_bound = 2},
}

local function quantity(inventory, item_id)
    if type(inventory) ~= "table" or inventory.status ~= "ok" or type(inventory.items) ~= "table" then
        return nil
    end
    local total, found = 0, false
    for _, item in ipairs(inventory.items) do
        if item.inventory_type == 2 and item.item_id == item_id then
            found = true
            if type(item.quantity) ~= "number" or item.quantity < 0 or item.quantity % 1 ~= 0 then return nil end
            total = total + item.quantity
        end
    end
    return found and total or 0
end

function M.match(world, target_map, inventory, now)
    if not world.ready or type(world.map_id) ~= "number" or type(world.scene_generation) ~= "number" then return nil end
    for _, policy in ipairs(policies) do
        if policy.source_map == world.map_id and policy.target_map == target_map
            and policy.saved_maps_lower_bound >= minimum_saved_maps then
            local available = quantity(inventory, policy.item_id)
            if available and available > 0 then
                return {
                    source_map = policy.source_map,
                    source_generation = world.scene_generation,
                    item_id = policy.item_id,
                    target_map = policy.target_map,
                    quantity_before = available,
                    saved_maps_lower_bound = policy.saved_maps_lower_bound,
                    phase = "settle",
                    started_at = now,
                }
            end
            return nil
        end
    end
    return nil
end

function M.step(state, context, world, now)
    if not world.ready or type(world.map_id) ~= "number" or type(world.scene_generation) ~= "number" then
        return "running"
    end
    if world.scene_generation ~= state.source_generation then
        if world.map_id == state.target_map then return "done" end
        return "failed", "unexpected_destination"
    end
    if world.map_id ~= state.source_map then return "failed", "unexpected_destination" end

    if state.phase == "settle" then
        context.game.player.stop("owned")
        if now - state.started_at >= 3 then return "fallback", "preflight_timeout" end
        local character = context.game.character or {}
        local status = context.game.player.status()
        if character.on_ground ~= true or character.action_idle ~= true or character.attacking == true
            or status.busy ~= false or status.blocked_reason ~= nil or #status.held > 0 then
            return "running"
        end
        for _, slot in pairs(status.slots) do
            if slot.input_action ~= nil then return "running" end
        end
        local available = quantity(context.game.inventory, state.item_id)
        if available == nil then return "fallback", "inventory_unavailable" end
        if available ~= state.quantity_before then return "fallback", "inventory_changed" end
        local ok, reason = context.game.player.return_scroll(state.item_id)
        if not ok then
            if reason == "input_busy" then return "running" end
            return "fallback", reason or "request_rejected"
        end
        state.phase = "wait"
        state.requested_at = now
        return "running", "requested"
    end

    local status = context.game.player.status().slots.transaction
    local own_feedback = status.feedback_session_id == context.tick.script_id
    if own_feedback and status.dispatched == true then state.dispatched = true end
    local available = quantity(context.game.inventory, state.item_id)
    if available == nil then
        state.inventory_unknown = true
    elseif available < state.quantity_before then
        state.consumed = true
    elseif available > state.quantity_before then
        state.inventory_changed = true
    end
    local uncertain = state.dispatched or state.consumed or state.inventory_unknown or state.inventory_changed
    if own_feedback and status.input_action == nil and status.dispatched == false and not uncertain
        and status.reason ~= nil and status.reason ~= "" and status.reason ~= "native_input_cleared" then
        return "fallback", status.reason
    end
    if now - state.requested_at >= 5 then return "failed", "result_unknown" end
    return "running"
end

return M
