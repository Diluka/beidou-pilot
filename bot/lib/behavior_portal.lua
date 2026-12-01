-- The accepted callback reason is observable by exact session ID even after
-- cancellation. It describes what to confirm, not a successful map change.
local M = {}

local CONFIRM_WINDOW = 3

function M.armed_deadline(route)
    if not route.portal_wait and type(route.rope_portal_armed) == "number" then
        return route.rope_portal_armed + CONFIRM_WINDOW
    end
end

function M.receipt(route)
    if not route or not route.generation then return nil end
    local armed_deadline = M.armed_deadline(route)
    local deadline = armed_deadline or route.portal_wait and route.portal_wait + CONFIRM_WINDOW
    if not deadline then return nil end
    local leg = route.alternate or route.legs[route.index]
    local next_index = leg.next_index or route.index + 1
    local next_leg = route.legs[next_index]
    return {kind = "portal_pending", source_map_id = leg.map, scene_generation = route.generation,
        expected_map_id = next_leg and next_leg.map or route.goal, deadline = deadline,
        rope_armed_only = armed_deadline ~= nil or nil}
end

function M.matches(receipt, world, now)
    local generation = world.scene_generation
    return generation ~= nil and generation ~= receipt.scene_generation and world.map_id == receipt.expected_map_id
        and (not receipt.rope_armed_only or generation > receipt.scene_generation and now < receipt.deadline)
end

function M.record(context, state, route, controller, request_id)
    local receipt = M.receipt(route)
    if receipt and (not receipt.rope_armed_only or context.tick.time < receipt.deadline) then
        receipt.controller_session_id, receipt.request_id = controller, request_id
        receipt.character_id = context.game.character.id
        state.portal_receipt = receipt
    end
end

function M.reason(context, ordinary)
    local receipt = context.state.portal_receipt
    if receipt then
        local world, character = context.game.world, context.game.character
        local now = context.tick.time
        if receipt.rope_armed_only and now >= receipt.deadline
            or world and world.ready and M.matches(receipt, world, now) and character and character.id == receipt.character_id then
            context.state.portal_receipt = nil
        else return receipt end
    end
    return ordinary
end

return M
