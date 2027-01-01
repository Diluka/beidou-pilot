-- 废都由玩家带队时，仍在克鲁特旁独立丢证，不排队、不追人。
local handoff = require("lib.party_quest.handoff")
local protocol = require("lib.kpq.protocol")
local M = {}

function M.step(ctx, s, q)
    local first = ctx.game.world.map_id == 103000800
    s.rules = {
        map = first and 103000800 or 103000804,
        item = 4001008,
        one_each = first,
        target = first and #q.crew or 10,
        untracked = not q.bot_leader and not q.is_leader,
        invite = protocol.invite,
        landed = protocol.landed,
    }
    return handoff.step(ctx, s, q)
end

return M
