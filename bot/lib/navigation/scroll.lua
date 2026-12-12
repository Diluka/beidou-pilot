-- 通用卷只接受已实测的来源、物品和目标组合。每个 tick 会话只有一次原生事务额度。
local M = {}
local edge = {from = 100030000, to = 100000000, item_id = 2030000, verified = true}
M.edges = {edge}

local function quantity(inv)
    if inv.status ~= "ok" or not inv.checksums_valid then return end
    local n = 0
    for _, item in ipairs(inv.items) do
        if item.inventory_type == 2 and item.item_id == edge.item_id then
            if not item.quantity or item.quantity < 0 then return end
            n = n + item.quantity
        end
    end
    return n
end

function M.begin(context, leg)
    if leg.from ~= edge.from or leg.to ~= edge.to or leg.item_id ~= edge.item_id then
        return nil, "scroll_not_verified"
    end
    local game = context.game
    return {started = context.tick.time, generation = game.world.scene_generation, actor = game.character.id}
end

function M.step(state, context)
    local game, now = context.game, context.tick.time
    local world, actor, player = game.world, game.character, game.player
    if actor.id ~= state.actor then return "failed", "character_changed" end
    local count = quantity(game.inventory)
    if state.sent then
        if world.map_id ~= edge.from and world.map_id ~= edge.to then return "failed", "unexpected_destination" end
        if world.map_id == edge.to and world.scene_generation ~= state.generation and count == state.before - 1 then
            return "confirmed", count
        end
        if now - state.sent >= 8 then return "failed", "scroll_unconfirmed" end
        return "waiting"
    end
    if world.map_id ~= edge.from or world.scene_generation ~= state.generation then return "failed", "map_changed" end
    if not count or count <= 10 then return "failed", "scroll_reserve" end
    if now - state.started >= 3 then return "failed", "scroll_not_idle" end
    local status = player.status()
    if not actor.on_ground or not actor.action_idle or actor.attacking or status.busy ~= false
        or status.blocked_reason or #status.held > 0 then return "waiting" end
    for _, slot in pairs(status.slots) do
        if slot.input_action then return "waiting" end
    end
    local ok, why = player.return_scroll(edge.item_id)
    if not ok or why == "already_requested" then return "failed", why or "scroll_rejected" end
    state.before, state.sent = count, now
    return "waiting"
end

return M
