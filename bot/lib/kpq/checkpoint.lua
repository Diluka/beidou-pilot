-- 工作台只保存执行者编号。任务进度取同一原版实例、同一角色的最后一次有效回调，
-- 不从文件反序列化游戏状态，也不从背包猜题。没有这份记录，不能中途接管。
local M = {}
local first, last = 103000800, 103000804

-- 只供亲历城→首关的主控和已报名执行者使用。已知身份变化不是缺读，交回原校验立即停止。
function M.waiting_identity(c, binding)
    if not c then return true end
    if c.id and c.id ~= binding.actor or c.hp and c.hp <= 0 then return false end
    local p = c.party
    if not p or p.status == "unknown" then return true end
    return p.status == "joined" and p.id == binding.party and p.generation == binding.generation
        and p.leader_id == binding.leader and (not c.id or not c.hp)
end

function M.remember(ctx, id)
    local file = io.open(ctx.state.bot_root .. "/kpq.session", "wb")
    if not file then return false end
    local written = file:write(id)
    return file:close() and written ~= nil
end

function M.previous(ctx)
    local file = io.open(ctx.state.bot_root .. "/kpq.session", "rb")
    if not file then return end
    local id = file:read(33)
    file:close()
    if id and #id == 32 and id:match("^%x+$") then return id end
end

-- 未决交易与窗口只归原执行者。新执行者不能接过 drop_ref、NPC 页、过门按键或领取意图。
function M.capture(s, q, b)
    local stage, transfer = q.stage, q.transfer
    if q.map < first or q.map > last + 1 or q.dialog or stage.dialog or stage.wait or stage.sharing
        or (transfer.turn and not q.received[b.actor]) or (q.submitting and not q.submitted)
        or q.gate.enter or (stage.move and stage.move.enter) or q.prize.talking or q.prize.replied then return end
    return {
        actor = b.actor, party = b.party, generation = b.generation, roster = b.roster, scene = q.scene,
        controller = s.controller, started = b.started, joined = q.joined, announced = q.announced,
        number = s.number, outbox = q.outbox, ready = q.ready, gathered = q.gathered, received = q.received,
        pass_done = q.pass_done, collected = q.collected, next_report = stage.next_report,
        next_share = stage.next_share, total = transfer.total, index = transfer.index, invited = transfer.invited,
        closed = q.closed, submitted = q.submitted, cooldown = q.cooldown, rewarded = s.rewarded,
        group = stage.group, anchor = stage.anchor, drawn = stage.drawn, tried = stage.tried, targets = stage.targets,
        pending = stage.pending, wrong = stage.wrong, changed = stage.changed,
    }
end

function M.match(ctx, progress, roster)
    local c, w = ctx.game.character, ctx.game.world
    local p = c.party
    local record = type(progress) == "table" and progress.checkpoint
    if not record or record.__truncated or progress.__truncated or not record.started or not roster
        or record.actor ~= c.id or record.roster ~= roster or record.party ~= p.id or record.generation ~= p.generation
        or progress.leader ~= p.leader_id or progress.map_id ~= w.map_id or record.scene ~= w.scene_generation
        or ctx.tick.time >= record.started + 2100 then return end
    return record
end

-- 原生返回值的表键按字符串传递，数字键包括角色 ID、站位组合和原发言顺序。
local function numbered(rows)
    local result = {}
    for key, value in pairs(rows or {}) do result[tonumber(key)] = value end
    return result
end

function M.restore(s, q, progress)
    local r = progress.checkpoint
    s.number, s.bot_leader, s.rewarded = r.number, progress.bot_leader, r.rewarded
    q.joined, q.announced, q.collected = r.joined, r.announced, r.collected
    q.ready, q.gathered, q.received = numbered(r.ready), numbered(r.gathered), numbered(r.received)
    q.pass_done, q.outbox = r.pass_done, numbered(r.outbox)
    q.transfer = {total = r.total, index = r.index, invited = r.invited}
    q.closed, q.submitted, q.cooldown = r.closed, r.submitted, r.cooldown
    if q.map == first then
        q.stage = {goal = progress.goal, next_report = r.next_report, next_share = r.next_share}
    elseif q.map < last and r.tried then
        q.stage = {move = {}, x = {}, y = {}, tried = numbered(r.tried), pending = numbered(r.pending),
            group = r.group, anchor = r.anchor, drawn = r.drawn, targets = numbered(r.targets),
            wrong = r.wrong, changed = r.changed}
    elseif q.map == last and r.pending then
        q.stage = {pending = numbered(r.pending)}
    end
end

return M
