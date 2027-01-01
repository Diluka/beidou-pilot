-- 每端只按可信的本局名册分工，不受可见玩家顺序影响。队长可以是最后一名占位者，也可留在场外。
local M = {}

function M.identity(c, required)
    local p = c and c.party
    if not p or p.status ~= "joined" or #p.member_ids < required or #p.member_ids > required + 1 then return end
    local ids, seen = {}, {}
    for _, id in ipairs(p.member_ids) do
        ids[#ids + 1] = math.tointeger(id)
        seen[id] = true
    end
    if not seen[p.leader_id] or not seen[c.id] then return end
    return table.concat(ids, ","), p
end

function M.matches(c, binding, required)
    local roster, party = M.identity(c, required)
    return roster == binding.roster
        and party.id == binding.party
        and party.generation == binding.generation
        and party.leader_id == binding.leader
        and c.id == binding.actor
        and c.hp
        and c.hp > 0
end

function M.bind(q, s, party)
    q.members, q.crew, q.names, q.outbox = {}, {}, {}, {}
    for _, id in ipairs(party.member_ids) do
        q.members[#q.members + 1] = math.tointeger(id)
        if id ~= q.leader then q.crew[#q.crew + 1] = id end
    end
    q.say = function(text)
        s.number = (s.number or 0) + 1
        q.outbox[#q.outbox + 1] = { number = s.number, text = text }
    end
end

function M.observe(ctx, q)
    local c, scene = ctx.game.character, ctx.game.scene
    q.players, q.all = { [c.id] = c }, scene.players_complete == true
    for _, peer in ipairs(scene.players or {}) do
        if peer.character_id and peer.x and peer.y then
            if q.players[peer.character_id] then q.all = false end
            q.players[peer.character_id] = peer
        end
    end
    for _, id in ipairs(q.members) do
        local peer = q.players[id]
        if not peer or not peer.name then
            q.all = false
        elseif id ~= c.id then
            q.names[peer.name] = id
        end
    end
end

-- 只有完整观察到前面的人都已离场，才开始留出两秒换图时间。Bot 队长最后过门。
function M.wait_gate(ctx, q)
    local now, id = ctx.tick.time, ctx.game.character.id
    if q.crew[1] == id then return false end
    for _, other in ipairs(q.crew) do
        if other == id then break end
        if ctx.game.scene.players_complete ~= true or q.players[other] then
            q.gate_empty = nil
            return true
        end
    end
    q.gate_empty = q.gate_empty or now
    return now - q.gate_empty < 2
end

return M
