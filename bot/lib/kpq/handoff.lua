-- 队聊只排交接顺序。丢证、拾取和入包分别在动作所属客户端核实。
local protocol = require("lib.kpq.protocol")
local M = {}
local PASS = 4001008

-- 拾取键没有目标参数；从空地开始，范围内不得有第二件物品。
local function ground(scene, c, turn)
    local found
    for _, d in ipairs(scene.drops) do
        if not d.x or not d.y or not d.object_id or d.object_id <= 0 then return nil, "drop_unknown" end
        if math.abs(d.x - c.x) < 75 and math.abs(d.y - c.y) < 60 then
            if
                not turn
                or found
                or d.item_id ~= PASS
                or turn.old[d.object_id]
                or (turn.object and d.object_id ~= turn.object)
            then
                return nil, "handoff_ambiguous"
            end
            found = d
        end
    end
    return found
end

local function begin(ctx, q, id)
    local old = {}
    for _, d in ipairs(ctx.game.scene.drops) do
        old[d.object_id] = true
    end
    local last = q.pickups[#q.pickups]
    return {
        id = id,
        count = math.tointeger(q.gathered[id]),
        before = q.passes,
        started = ctx.tick.time,
        seq = last and last.seq or 0,
        old = old,
    }
end

-- 出包前后对照同栏、同槽及其他物品，不能只看总数。引用仅供提交当拍使用。
local function inventory(items)
    local source, others = nil, {}
    for _, item in ipairs(items) do
        if item.item_id == PASS then
            if source or item.inventory_type ~= 4 then return end
            source = item
        else
            others[#others + 1] = ("%d:%d:%d:%s"):format(
                item.inventory_type,
                item.slot,
                item.item_id,
                tostring(item.quantity)
            )
        end
    end
    table.sort(others)
    return source, table.concat(others, "|")
end

local function give(ctx, s, q, id)
    local g, now = ctx.game, ctx.tick.time
    local c, p, leader = g.character, g.player, q.players[q.leader]
    local dx = leader.x - c.x
    if math.abs(dx) > 18 then
        p.move(dx > 0 and "right" or "left")
        s.still = nil
        return
    end
    if not s.still or c.x ~= s.x or leader.x ~= s.leader_x then
        s.still, s.x, s.leader_x = now, c.x, leader.x
        return
    end
    if now - s.still < 0.25 then return end
    if not c.drop_gate_open then return end
    local source, others = inventory(g.inventory.items)
    if not source or not source.drop_ref or source.quantity ~= q.passes or not source.slot or source.slot <= 0 then
        return "failed", "handoff_source"
    end
    local turn = begin(ctx, q, id)
    turn.slot, turn.others = source.slot, others
    s.turn = turn
    local ok, reason = p.drop_item(source.drop_ref, turn.count)
    if not ok then return "failed", reason end
end

local function outgoing(ctx, turn, q)
    local tx, session = ctx.game.player.status().slots.transaction, ctx.tick.script_id
    if not turn.sent and tx.feedback_session_id == session then
        if tx.effect == "rejected" and tx.dispatched == false then return "failed", tx.reason end
        turn.sent = tx.input_action == "drop_item" and tx.session_id == session and tx.dispatched
    end
    if q.passes == nil then return end
    if not turn.debited then
        local source, others = inventory(ctx.game.inventory.items)
        if others ~= turn.others then return "failed", "handoff_inventory_changed" end
        if q.passes == 0 and not source then
            turn.debited = true
        elseif not source or source.slot ~= turn.slot or source.quantity ~= turn.count or q.passes ~= turn.before then
            return "failed", "handoff_source_changed"
        end
    elseif q.passes ~= 0 then
        return "failed", "handoff_inventory_changed"
    end
    if not turn.sent or not turn.debited then return end
    -- 玩家可能在本端看到 landed 之前就捡起，须有同一新物件的本人实收事件。
    if turn.picked then return "delivered" end
    if turn.landed and not turn.notified then
        q.say(q.bot_leader and protocol.landed:format(turn.object) or "通行证已落地，队长请捡。")
        turn.notified = true
    end
end

local function incoming(ctx, s, q, turn, drop)
    local now, p, c = ctx.tick.time, ctx.game.player, ctx.game.character
    for _, msg in ipairs(q.messages) do
        if msg.id == turn.id and msg.signal.kind == "landed" then turn.reported = msg.signal.object end
    end
    if turn.reported and turn.object and turn.reported ~= turn.object then
        return "failed", "handoff_object_mismatch"
    end
    if q.passes == nil then return end
    if q.passes ~= turn.before then
        if not turn.touched or q.passes ~= turn.before + turn.count then return "failed", "handoff_unexpected_gain" end
        if turn.picked and q.received[turn.id] then
            s.total, s.index, s.turn = q.passes, s.index + 1, nil
        end
        return
    end
    if
        turn.picked
        or not turn.reported
        or not drop
        or not drop.landed
        or not q.all
        or q.hold
        or not c.on_ground
        or not c.action_idle
        or (turn.next and now < turn.next)
    then
        return
    end
    if math.abs(drop.x - c.x) >= 65 or math.abs(drop.y - c.y) >= 50 then return end
    local ok, reason = p.pickup()
    if not ok then return "failed", reason end
    turn.touched, turn.next = true, now + 0.6
end

local function observe(ctx, s, q)
    local turn, g = s.turn, ctx.game
    local drop, reason
    if g.scene.drops_complete then
        drop, reason = ground(g.scene, g.character, turn)
        if reason then return "failed", reason end
        if drop then
            turn.object = drop.object_id
            turn.landed = turn.landed or drop.landed
        end
    end
    for _, event in ipairs(q.pickups) do
        if turn.object and event.seq > turn.seq and event.object_id == turn.object then
            if event.character_id ~= q.leader or event.pet ~= false then return "failed", "handoff_wrong_picker" end
            turn.picked = true
        end
    end
    if not q.is_leader and not turn.sent and not turn.object then
        local tx = g.player.status().slots.transaction
        if tx.feedback_session_id == ctx.tick.script_id and tx.dispatched == false then
            if tx.effect == "rejected" and (tx.reason == "drop_gate_interrupted" or tx.reason == "drop_native_gate_closed") then
                g.player.stop("owned")
                s.turn, s.still = nil, nil
                return
            end
            if tx.session_id == ctx.tick.script_id and tx.input_action == "drop_item" and tx.effect == "unknown" then
                return
            end
        end
    end
    if ctx.tick.time - turn.started > 45 then return "failed", "handoff_unconfirmed" end
    if q.is_leader then return incoming(ctx, s, q, turn, drop) end
    return outgoing(ctx, turn, q)
end

local function step(ctx, s, q)
    local g = ctx.game
    local c, map = g.character, g.world.map_id
    if (map ~= 103000800 and map ~= 103000804) or not c.hp or c.hp <= 0 then return "failed", "handoff_state" end
    if q.clear then return end -- 由主控直接接管过门或领奖，不再丢证或提交。
    if s.turn then
        q.phase = q.is_leader and "receive_pass" or "confirm_pass"
        return observe(ctx, s, q)
    end
    q.phase = "wait_pass"
    if not q.bot_leader and not q.all and g.scene.players_complete and q.passes and q.passes > 0 and not s.missing then
        for _, id in ipairs(q.crew) do
            if not q.players[id] then
                q.say("还有队员不在图里，通行证先留在我包里。")
                s.missing = true
                break
            end
        end
    end
    if not q.is_leader and q.bot_leader and c.name then
        for _, msg in ipairs(q.messages) do
            if msg.id == q.leader and msg.signal.kind == "invite" and msg.signal.name == c.name then s.invited = true end
        end
    end
    if q.bot_leader and q.gathered[q.leader] == nil then return end
    -- 玩家带首关，每人独立换一张。排在后面的人还没换证，不影响前面的人交给队长。
    local individual = map == 103000800 and not q.bot_leader and not q.is_leader
    local total = q.bot_leader and q.gathered[q.leader] or 0
    for _, id in ipairs(q.crew) do
        local n = q.gathered[id]
        if n == nil then
            if not individual then return end
        else
            if not math.tointeger(n) or n < 0 or (map == 103000800 and n ~= 1) then return "failed", "handoff_count" end
            total = total + n
        end
    end
    local target = map == 103000800 and #q.crew or 10
    if total > target or (q.bot_leader and total ~= target) then return "failed", "handoff_count" end
    if q.passes == nil then return end
    local id
    if q.is_leader then
        s.total, s.index = s.total or q.gathered[q.leader], s.index or 1
        if q.passes ~= s.total then return "failed", "handoff_unexpected_gain" end
        while q.crew[s.index] and q.gathered[q.crew[s.index]] == 0 do
            s.index = s.index + 1
        end
        id = q.crew[s.index]
        if not id then
            if q.passes == target then return "submitted_ready" end
            return "failed", "handoff_count"
        end
    else
        id = c.id
        if q.passes ~= q.gathered[id] then return "failed", "handoff_source_changed" end
        if q.passes == 0 then return "delivered" end
        if q.bot_leader and not s.invited then return end
        for _, other in ipairs(q.crew) do
            if other == id then break end
            -- 只有明确因退券停手且未报持证的前人可以让过。沉默或等得久都不是收据。
            if not q.gathered[other] then
                if not q.coupon_stopped[other] then return end
            elseif q.gathered[other] > 0 and not q.received[other] then
                return
            end
        end
        local leader = q.players[q.leader]
        if not leader or math.abs(leader.y - c.y) >= 12 or math.abs(leader.x - c.x) > 90 then
            s.still = nil
            if not q.bot_leader and not s.called then
                q.say("队长，请到克鲁特身边站好，我把通行证交给你。")
                s.called = true
            end
            return
        end
    end
    if
        not q.all
        or q.hold
        or ctx.tick.control_release_pending
        or not c.on_ground
        or not c.action_idle
        or not g.scene.drops_complete
    then
        s.still = nil
        return
    end
    -- 上一件物品可能还在播拾取动画，等列表清空后再开始下一轮。
    local _, blocked = ground(g.scene, c)
    if blocked then
        s.still = nil
        return
    end
    if q.is_leader then
        if not q.players[id].name then return end
        s.turn = begin(ctx, q, id)
        q.say(protocol.invite:format(q.players[id].name))
    else
        return give(ctx, s, q, id)
    end
end

function M.step(ctx, s, q)
    local p = ctx.game.player
    p.move(nil)
    p.pickup(false)
    if not s.result then
        s.result, s.reason = step(ctx, s, q)
    end
    if s.result == "failed" then p.stop("owned") end
    return s.result, s.reason
end

return M
