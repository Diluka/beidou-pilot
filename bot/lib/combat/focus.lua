-- 只在本端比较可见的队友出手和怪物血条。广播没有目标，以下都是接战线索，不作命中或击杀归因。
local band = require("lib.hunt.band")
local cells = require("lib.hunt.cells")
local explore = require("lib.combat.explore")
local M = {}

-- 沿用战场对连续掉血的两秒窗口；位置仅限定同一小片战场，不代替任何一方的射程检查。
local WINDOW = 2
local function nearby(peer, mob)
    return peer and math.abs(peer.y - mob.y) <= 80 and math.abs(peer.x - mob.x) <= 360
end

-- 两次下降必须分别伴有同一队友的新广播；缓存、序号跳变或一次出手不能推算节奏。
local function progress(view, old, mob)
    local row = {hp = mob.hp_percent, seq = mob.hp_sequence, template = mob.template_id}
    local prev = old and old.rows[mob.object_id]
    if not prev or prev.template ~= row.template then return row end
    local now, peers = view.now, view.peers
    local peer = peers[prev.peer]
    local fresh = prev.at and now - prev.at < WINDOW and nearby(peer, mob) and peer.shot
    if row.seq == prev.seq and row.hp == prev.hp then return fresh and prev or row end
    if row.seq ~= prev.seq + 1 or row.hp >= prev.hp then return row end
    for who, p in pairs(peers) do
        if nearby(p, mob) and nearby(old.peers[who], mob) and nearby(p.shot, mob)
            and (not row.shot or p.shot.seq > row.shot) then
            row.at, row.peer, row.shot = now, who, p.shot.seq
        end
    end
    if fresh and row.peer == prev.peer and row.shot > prev.shot then
        row.interval = now - prev.at
        row.finish = now + row.hp * row.interval / (prev.hp - row.hp)
    end
    return row
end

function M.observe(ctx, state)
    local g, now = ctx.game, ctx.tick.time
    local scene, world, party = g.scene, g.world, band.party(g.character)
    local old = state.focus
    state.focus = nil
    if party.party_status ~= "joined" or not scene.players_complete or not scene.monsters_complete then return end
    if old and (old.map ~= world.map_id or old.generation ~= world.scene_generation or old.actor ~= party.character_id
        or old.party_id ~= party.party_id or old.revision ~= party.party_generation or now - old.now >= WINDOW
        or ctx.tick.overrun) then old = nil end

    local peers, members = {}, {party.character_id}
    for _, p in ipairs(scene.players) do
        local id = p.character_id
        if p.x and p.y and cells.relation(party, id) == "teammate" then
            if peers[id] then return end
            peers[id] = {x = p.x, y = p.y}
            members[#members + 1] = id
        end
    end
    if not next(peers) then return end
    local events, seq = cells.remote(g.remote_attacks, world.map_id, world.scene_generation, old and old.seq)
    local view = {
        now = now, map = world.map_id, generation = world.scene_generation, actor = party.character_id,
        party_id = party.party_id, revision = party.party_generation, members = members,
        seed = old and old.seed or explore.seed(party.party_id + world.map_id, os.time()),
        peers = peers, seq = seq, rows = {}, pressure = {},
    }
    state.focus = view
    if events then
        for id, p in pairs(peers) do
            local before = old.peers[id]
            if before and before.shot and now - before.shot.at < WINDOW then p.shot = before.shot end
        end
        for _, event in ipairs(events) do
            local p = peers[event.character_id]
            local at = now - event.age_ms / 1000
            if p and old.peers[event.character_id] and at >= old.now and at <= now then
                p.shot = {at = at, seq = event.seq, x = p.x, y = p.y}
            end
        end
    end
    for _, mob in ipairs(scene.monsters) do
        local id = mob.object_id
        if mob.active ~= false and id and mob.x and mob.y and (not mob.hp_percent or mob.hp_percent > 0) then
            if old and old.target == id and old.template == mob.template_id then
                view.target, view.template = id, old.template
            end
            if mob.hp_source == "server_mob_hp" and mob.hp_sequence and mob.hp_percent then
                view.rows[id] = progress(view, events and old, mob)
            end
            for _, p in pairs(peers) do
                if nearby(p, mob) then p.alone = p.alone and 0 or id end
            end
        end
    end
    -- 没有血条时，唯一邻近活怪持续在场、同一队友反复出手只算局部压力，不据此跨台赶路。
    for who, p in pairs(peers) do
        local before, id = old and old.peers[who], p.alone
        if p.shot and id and id > 0 and not view.rows[id] and before and before.alone == id then
            if before.start and before.shot and p.shot.at - before.shot.at < WINDOW then
                p.start, p.count = before.start, before.count + (p.shot.seq ~= before.shot.seq and 1 or 0)
            elseif p.shot.at >= old.now then
                p.start, p.count = p.shot.at, 1
            end
            if p.count and p.count >= 3 and p.shot.at - p.start >= WINDOW then view.pressure[id] = who end
        end
    end
    return view
end

function M.remaining(view, mob)
    local row = view and view.rows[mob.object_id]
    -- 超过预计结束时间仍在场，原节奏已不能解释现场，等新样本再判断。
    if row and row.finish and row.finish > view.now then return row.finish - view.now end
end

function M.priority(view, mob)
    local left = M.remaining(view, mob)
    if not left then return 0 end
    local row = view.rows[mob.object_id]
    -- 短于观察窗或按最新降幅再两次就能清掉时，不值得让其他人转火。
    return left > WINDOW and row.finish - row.at > 2 * row.interval and 1 or -1
end

-- 只比较调用方已经许可互换的候选。慢怪以对象号稳定决胜；近似候选才按人分开，续打不重抽。
function M.pick(view, candidates, best)
    if not view or not best or #candidates < 2 then return best end
    local slow, pressure, held, near = nil, nil, nil, {}
    for _, candidate in ipairs(candidates) do
        local mob = candidate.mob
        local priority = M.priority(view, mob)
        if priority == 1 and (candidate.ready or candidate.distance <= best.distance + 96)
            and (not slow or mob.object_id < slow.mob.object_id) then slow = candidate end
        if candidate.ready and view.pressure[mob.object_id]
            and (not pressure or mob.object_id < pressure.mob.object_id) then pressure = candidate end
        if math.abs(candidate.distance - best.distance) <= 24 then
            if mob.object_id == view.target then held = candidate end
            if priority == 0 then near[#near + 1] = candidate end
        end
    end
    if slow or pressure or held then return slow or pressure or held end
    if #near == 0 then return best end
    if #near == 1 then return near[1] end
    -- 同图远处的队员不占本地分散位次，否则两名近处队友可能被夹在中间的第三人挤到同一侧。
    local members = {view.actor}
    for id, peer in pairs(view.peers) do
        for _, candidate in ipairs(near) do
            if nearby(peer, candidate.mob) then
                members[#members + 1] = id
                break
            end
        end
    end
    if #members == 1 then return best end
    table.sort(near, function(a, b) return a.mob.object_id < b.mob.object_id end)
    return near[explore.index(#near, view.actor, members, view.seed + near[1].mob.object_id)]
end

function M.commit(ctx, view, mob)
    if not view then return end
    if view.target ~= mob.object_id and M.priority(view, mob) == 1 then
        ctx.game.log(("协作集火意图 对象%d 队友%d 预计剩余%.1f秒"):format(
            mob.object_id, view.rows[mob.object_id].peer, M.remaining(view, mob)))
    elseif view.target ~= mob.object_id and view.pressure[mob.object_id] then
        ctx.game.log(("协作就地支援 对象%d 队友%d 持续出手，血量未知"):format(mob.object_id, view.pressure[mob.object_id]))
    end
    view.target, view.template = mob.object_id, mob.template_id
end

return M
