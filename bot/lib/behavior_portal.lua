-- The accepted callback reason is observable by exact session ID even after
-- cancellation. It describes what to confirm, not a successful map change.
local M = {}

function M.receipt(route)
    if not route or not route.portal_wait or not route.generation then return nil end
    local leg = route.alternate or route.legs[route.index]
    local next_index = leg.next_index or route.index + 1
    local next_leg = route.legs[next_index]
    return {kind = "portal_pending", source_map_id = leg.map, scene_generation = route.generation,
        expected_map_id = next_leg and next_leg.map or route.goal, deadline = route.portal_wait + 3}
end

function M.record(context, state, route, controller, request_id)
    local receipt = M.receipt(route)
    if receipt then
        receipt.controller_session_id, receipt.request_id = controller, request_id
        receipt.character_id = context.game.character.id
        state.portal_receipt = receipt
    end
end

function M.reason(context, ordinary)
    local receipt = context.state.portal_receipt
    if receipt then
        local world, character = context.game.world, context.game.character
        if world and world.ready and world.scene_generation ~= nil and world.scene_generation ~= receipt.scene_generation
            and world.map_id == receipt.expected_map_id and character and character.id == receipt.character_id then
            context.state.portal_receipt = nil
        else return receipt end
    end
    return ordinary
end

return M
