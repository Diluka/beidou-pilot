-- 按真实地图推进。只在中断当关恢复进度，过门后不复用对话、落地物或上一关的队聊。
local dialog = require("lib.party_quest.dialog")
local first = require("lib.kpq.first")
local final = require("lib.kpq.final")
local handoff = require("lib.kpq.handoff")
local puzzle = require("lib.kpq.puzzle")
local prize = require("lib.kpq.prize")
local protocol = require("lib.kpq.protocol")
local checkpoint = require("lib.kpq.checkpoint")
local M = {}
local city, start, last, bonus, exit = 103000000, 103000800, 103000804, 103000805, 103000890

local function scene(ctx, s, b)
    local c, w = ctx.game.character, ctx.game.world
    local p = c.party
    local map = w.map_id
    if not p or p.status ~= "joined" or p.id ~= b.party or p.generation ~= b.generation or p.leader_id ~= b.leader
        or c.id ~= b.actor or not c.hp or c.hp <= 0 then return nil, "kpq_identity_changed" end
    if s.q and s.q.scene == w.scene_generation and s.q.map == map then return s.q end
    local old = s.q and s.q.map
    local resume
    if map == city and old == exit then return nil, s.completed and "home" or "left_early" end
    if not old and b.resume_from then
        local prior = ctx.tick.session_status(b.resume_from)
        resume = prior and prior.accepted_return_reason
        if not prior or not prior.control_released or prior.status == "running" or prior.status == "starting"
            or not checkpoint.match(ctx, resume, b.roster) then return nil, "kpq_recovery_unconfirmed" end
    elseif old == bonus and map == exit then s.completed = s.rewarded
    elseif old == last and map == bonus and s.q.clear then s.rewarded = true
    elseif old and map == exit then s.completed = false
    elseif not old and map == city and b.signup then s.bot_leader = true
    elseif map == start and (not old or old == city) then s.bot_leader = b.signup
    elseif not old or map ~= old + 1 or map > last or not s.q.clear then return nil, "unexpected_map" end
    local q = {scene = w.scene_generation, map = map, entered = os.time(), leader = b.leader, is_leader = c.id == b.leader,
        crew = {}, members = {}, ready = {}, gathered = {}, received = {}, phase = "entering",
        stage = {}, transfer = {}, gate = {}, prize = {}, outbox = {}, names = {}, start = ctx.tick.time}
    for _, id in ipairs(p.member_ids) do
        q.members[#q.members + 1] = math.tointeger(id)
        if id ~= q.leader then q.crew[#q.crew + 1] = id end
    end
    if table.concat(q.members, ",") ~= b.roster then return nil, "unexpected_roster" end
    q.say = function(text)
        s.number = (s.number or 0) + 1
        q.outbox[#q.outbox + 1] = {number = s.number, text = text}
    end
    if not s.catalog and b.catalog then s.catalog = require("lib.agent.condition_catalog").read(b.catalog) end
    q.catalog = s.catalog
    if resume then
        checkpoint.restore(s, q, resume)
        ctx.game.log(("废都续接 %d，原阶段 %s，原目标 %s"):format(map, resume.phase, tostring(resume.goal)))
        if (map == start or map == last) and not resume.clear then q.say(protocol.resume) end
    else
        ctx.game.log(("废都进入 %d，队长 %d，队伍 %s"):format(map, b.leader, b.roster))
    end
    s.q = q
    return q
end

local function observe(ctx, q)
    local g, c = ctx.game, ctx.game.character
    q.players, q.all = {[c.id] = c}, g.scene.players_complete == true
    for _, peer in ipairs(g.scene.players or {}) do
        if peer.character_id and peer.x and peer.y then
            if q.players[peer.character_id] then q.all = false end
            q.players[peer.character_id] = peer
        end
    end
    for _, id in ipairs(q.members) do
        local peer = q.players[id]
        if not peer or not peer.name then q.all = false
        elseif id ~= c.id then q.names[peer.name] = id end
    end
    local inv = g.inventory
    q.passes, q.coupons, q.potions = nil, nil, nil
    if inv.status == "ok" and inv.checksums_valid and #inv.unavailable == 0 then
        q.passes, q.coupons, q.potions = 0, 0, 0
        for _, item in ipairs(inv.items) do
            if item.item_id == 4001007 then q.coupons = q.coupons + item.quantity
            elseif item.item_id == 4001008 then q.passes = q.passes + item.quantity
            elseif q.potions and item.inventory_type == 2 and item.item_id then
                local group = item.item_id // 10000
                if group >= 200 and group <= 202 or group == 205 then
                    q.potions = item.quantity and q.potions + item.quantity
                end
            end
        end
    end
    local events = g.scene.party_events
    if events then
        q.clear, q.wrong, q.pickups = events.clear, events.wrong, events.pickups
    end
    return events ~= nil
end

-- 只取本局主控转交、本人现场核实过的在队角色发言。消息只作进度提示，不能确认提交或开门。
local function messages(ctx, s, q)
    local batch = ctx.events.poll()
    local known_leader = s.bot_leader
    q.messages = q.messages or {}
    for _, e in ipairs(batch and batch.events or {}) do
        if e.source == s.controller and e.topic == "kpq.party" and e.value.scene == q.scene then
            local signal = e.value
            local id = q.names[signal.sender]
            if id then
                q.messages[#q.messages + 1] = {id = id, signal = signal}
                if q.map == start and signal.kind == "leading" and id == q.leader then s.bot_leader = true end
                if id ~= q.leader and signal.kind == "ready" then q.ready[id] = true end
                if signal.kind == "gather" and not q.gathered[id] then
                    q.gathered[id] = signal.count
                    if id == q.leader then s.bot_leader = true end
                end
                if signal.kind == "delivered" and id ~= q.leader and q.gathered[id] then q.received[id] = true end
                if signal.kind == "resume" and (q.map == start or q.map == last) and not q.clear then
                    -- 新会话收不到断线期间的队聊。只重报本人已经核实的进度，不重做交接。
                    local me = ctx.game.character.id
                    if q.is_leader and q.map == start then q.say(protocol.leading) end
                    local turn = q.transfer.turn
                    if q.is_leader and turn and turn.id == id and not turn.object and not turn.reported
                        and not turn.touched and not turn.picked then
                        q.say(protocol.invite:format(signal.sender))
                    end
                    if q.ready[me] then q.say(protocol.ready) end
                    if s.bot_leader and q.gathered[me] then
                        if q.received[me] and q.gathered[me] > 0 then
                            q.say(protocol.handed:format(q.gathered[me]))
                        elseif q.passes == q.gathered[me] then
                            q.say(protocol.gather:format(q.passes))
                        end
                    end
                end
                if signal.kind == "handed" and id ~= q.leader and (not q.gathered[id] or q.gathered[id] == signal.count) then
                    q.gathered[id], q.received[id] = signal.count, true
                end
            end
        end
    end
    q.bot_leader = s.bot_leader == true
    -- 自动队长的带队通知可能晚于本人归位。尚未提交时再补报持有量，不能再丢一次。
    local me = ctx.game.character.id
    if not known_leader and q.bot_leader and not q.is_leader and not q.transfer.turn and not q.pass_done
        and q.gathered[me] and q.passes == q.gathered[me] then q.say(protocol.gather:format(q.passes)) end
    if q.map == start then
        q.returning = true
        for _, id in ipairs(q.crew) do if not q.ready[id] then q.returning = false end end
    end
end

local function submit(ctx, q)
    q.phase = "submit"
    if not q.approved then
        local text, reason = q.talk(9020001)
        if reason then return "failed", reason end
        if not text then return end
        local pass = q.map == start and "恭喜你通过了这个关卡" or "恭喜你通过了所有的阶段"
        if not text:find(pass, 1, true) then return "failed", "submission_rejected" end
        q.approved = true
    end
    if not q.closed then
        local closed, reason = q.reply("next")
        if reason then return "failed", reason end
        if not closed then return end
        q.closed = ctx.tick.time
    end
    if q.passes == 0 and q.clear then q.submitted = true
    elseif ctx.tick.time - q.closed > 5 then return "failed", "submission_unconfirmed" end
end

local function combat(ctx, q)
    if q.submitting and not q.submitted then return submit(ctx, q) end
    if q.clear then
        -- 快速拾取后玩家可能已提交。清掉本会话仍持有的交证事务，再走门或领奖。
        if not q.released then
            ctx.game.player.stop("owned")
            q.released = true
            return
        end
        if q.map == start then return first.gate(ctx, q.gate, q) end
        return prize.step(ctx, q.prize, q)
    end
    local id = ctx.game.character.id
    if q.gathered[id] == nil then
        local module = q.map == start and first or final
        local status, why = module.step(ctx, q.stage, q)
        if q.collected and not q.ready[id] and not q.is_leader then
            q.ready[id] = true
            q.say(protocol.ready)
        end
        if status ~= "gathered" then return status, why end
        if not q.passes then return end
        q.gathered[id] = q.passes
        if q.bot_leader then q.say(protocol.gather:format(q.passes)) end
    end
    if q.pass_done or q.received[id] then q.phase = "wait_clear"; return end
    local result, why = handoff.step(ctx, q.transfer, q)
    if result == "failed" then return result, why end
    if result == "submitted_ready" then
        q.submitting = true
        ctx.game.player.stop("owned")
    elseif result == "dropped" or result == "empty" then
        ctx.game.player.stop("owned")
        q.pass_done, q.transfer.turn, q.phase = true, nil, "wait_clear"
        if result == "dropped" then q.say(("我在克鲁特旁丢下了%d张通行许可证。"):format(q.gathered[id])) end
    elseif result == "delivered" then
        ctx.game.player.stop("owned")
        q.received[id] = true
        if q.gathered[id] > 0 then q.say(protocol.delivered) end
    end
end

-- 按队员顺序放行，Bot 队长最后，不要求玩家等候。实测前人离场约一秒后本端才报新图，
-- 此后还会停在加载落点。只从完整缺席起留两秒错开首次按上，新图仍须重新核实全员。
local function wait_gate(ctx, q)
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

local function advance(ctx, s, q)
    if q.map == city then
        q.phase = "signup"
        if not q.all then return "failed", "kpq_missing_member" end
        if q.rejected then
            local closed, why = q.reply("next")
            if closed or why then return "failed", why or "signup_rejected" end
            return
        end
        -- 成功报名直接换图，不会出现对话。只允许一次实际派发。
        local text, why = q.talk(9020000)
        if why then return "failed", why end
        if text then
            if not text:find("另一个队伍已经进入", 1, true) and not text:find("你目前无法开始", 1, true) then
                return "failed", "signup_unexpected_dialog"
            end
            q.rejected = true
        end
        return
    end
    if q.map == bonus or q.map == exit then return prize.step(ctx, q.prize, q) end
    -- 机关按本局名册分配站位，先到者直接出发；全员互见与站稳由机关验题时核对。
    local battle = q.map == start or q.map == last
    if battle and not q.joined then
        if not q.all then
            if ctx.tick.time - q.start > 60 then return "failed", "missing_party" end
            return
        end
        q.joined = true
    end
    if q.clear and q.map < last then
        q.opened = q.opened or ctx.tick.time
        q.wait_gate = wait_gate(ctx, q)
        if q.wait_gate and ctx.tick.time - q.opened > 60 then return "failed", "gate_queue_timeout" end
    end
    if q.map == start and q.is_leader and not q.announced and ctx.tick.time - q.start > 3 then
        q.say(protocol.leading)
        q.announced = true
    end
    if battle then return combat(ctx, q) end
    return puzzle.step(ctx, q.stage, q)
end

function M.step(ctx, s, b, hold)
    local d = ctx.game.dialog
    local window = d and (d.dialog_open or d.focused_talk_dialog_open
        or d.registered_talk_dialog_open or d.script_dialog_open)
    if b.exit_scene then
        local c, w = ctx.game.character, ctx.game.world
        if c.id ~= b.actor or not c.hp or c.hp <= 0 then return "failed", "kpq_identity_changed" end
        if w.map_id == city and w.scene_generation ~= b.exit_scene then return "done", "returned" end
        if w.map_id ~= exit or w.scene_generation ~= b.exit_scene then return "failed", "unexpected_map" end
        if hold then ctx.game.player.stop("owned"); return true end
        if window and not (s.q and s.q.dialog) then
            ctx.game.player.stop("owned")
            return true, {map_id = exit, phase = "waiting_window", unused_dialog = d.dialog_address}
        end
        s.q = s.q or {map = exit, prize = {}}
        dialog.attach(ctx, s.q)
        local status, reason = prize.step(ctx, s.q.prize, s.q)
        if status == "failed" then return status, reason end
        return true, {map_id = exit, phase = s.q.phase}
    end
    -- 报名执行者可能比主控先看到切图。只在从城内切到首关时等待，不能重发报名或放宽关内失联。
    if b.signup and s.q and s.q.map == city and ctx.game.world.map_id == start
        and checkpoint.waiting_identity(ctx.game.character, b) then
        ctx.game.player.stop("owned")
        return true, {map_id = start, phase = "waiting_identity", leader = b.leader}
    end
    local q, why = scene(ctx, s, b)
    if not q then return why == "home" and "done" or "failed", why end
    local available = observe(ctx, q)
    messages(ctx, s, q)
    if q.outbox[1] and q.outbox[1].number == b.ack then table.remove(q.outbox, 1) end
    dialog.attach(ctx, q)
    q.hold = hold
    local external = window and not q.dialog
    local unused_dialog
    if hold or external or not available and q.map >= start and q.map <= last then
        -- 不替外部窗口点确认。保留已发起的原生事务，尤其不能在模态重入期间撤掉未返回的门禁。
        if not q.stage.sharing and (q.is_leader or not q.transfer.turn) and not q.dialog then
            ctx.game.player.stop("owned")
            if external then unused_dialog = d.dialog_address end
        end
        if external then q.phase = "waiting_window"
        elseif not available then q.phase = "waiting_party_events" end
    else
        local status, reason = advance(ctx, s, q)
        q.messages = nil
        if status == "failed" then return status, reason end
    end
    local msg = q.outbox[1]
    return true, {phase = q.phase, map_id = q.map, leader = q.leader, all = q.all, bot_leader = q.bot_leader,
        unused_dialog = unused_dialog,
        coupons = q.coupons, goal = q.stage.goal, passes = q.passes, wrong = q.wrong, clear = q.clear,
        say = msg and msg.text, number = msg and msg.number, checkpoint = checkpoint.capture(s, q, b)}
end

return M
