local point = require("lib.movement.point")
local gate = require("lib.party_quest.gate")
local policy = require("lib.lpq.climb")
local M = { busy = point.busy }

function M.to(ctx, s, x, y, margin) return point.to(ctx, s, x, y, margin or 10, policy(ctx.game.world.map_id), false) end

function M.portal(ctx, s, x, y)
    local ready, reason = point.to(ctx, s, x, y, 8, policy(ctx.game.world.map_id), true)
    if not ready then return nil, reason end
    return nil, gate.press(ctx, s, 6)
end

return M
