-- 废都由玩家带队时，仍在克鲁特旁独立丢证，不排队、不追人。
local handoff = require("lib.party_quest.handoff")
local protocol = require("lib.kpq.protocol")
local M = {}

-- 队长按物件号询证，排在本人之后的队员按名字询证。只重报本人已核实的交接。
function M.recheck(ctx, q, id, signal)
    local me, turn = ctx.game.character, q.transfer.turn
    if not q.received[me.id] or q.gathered[me.id] == 0 then return end
    if id == q.leader then
        if not turn or not signal.object or signal.object ~= turn.object then return end
    else
        if not signal.name or signal.name ~= me.name then return end
        for _, member in ipairs(q.crew) do
            if member == id then return end
            if member == me.id then break end
        end
    end
    q.transfer.replied = q.transfer.replied or {}
    if q.transfer.replied[id] then return end
    q.say(protocol.handed:format(q.gathered[me.id]))
    q.transfer.replied[id] = true
end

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
    local result, reason = handoff.step(ctx, s, q)
    -- 共用交接已核实物件、拾取者和增量，只缺队员确认。给正常队聊留出时间，只问一次。
    local turn = s.turn
    if not result and q.is_leader and turn and turn.picked and turn.touched and turn.reported == turn.object
        and q.passes == turn.before + turn.count and not q.received[turn.id] and not turn.asked then
        turn.waiting_since = turn.waiting_since or ctx.tick.time
        if ctx.tick.time - turn.waiting_since >= 5 then
            q.say(protocol.recheck:format(turn.object))
            turn.asked = true
        end
    elseif not result and s.invited and not turn and q.all then
        -- 队长已确认前一人并点名本人，但本端可能漏收。同一缺口只问一次，仍等原交接校验放行。
        for _, id in ipairs(q.crew) do
            if id == ctx.game.character.id or q.gathered[id] == nil then break end
            if q.gathered[id] > 0 and not q.received[id] then
                if s.previous ~= id then s.previous, s.ask_at = id, ctx.tick.time + 5 end
                if s.ask_at and ctx.tick.time >= s.ask_at then
                    q.say(protocol.recheck_member:format(q.players[id].name))
                    s.ask_at = nil
                end
                break
            end
        end
    end
    return result, reason
end

return M
