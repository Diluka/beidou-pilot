-- 一次只处理一位 NPC 的一页。提交、窗口出现、关闭和业务结果是不同的事实。
local M = {}

-- 由准备执行具体动作的步骤调用。等队友、等结果和等切图不需要结束外部窗口。
function M.blocked(q)
    if not q.external then return false end
    q.phase, q.blocked_dialog = "waiting_window", q.external.dialog_address
    return true
end

local function page(d)
    if d and d.dialog_open and d.lines then
        local text = table.concat(d.lines, "")
        if text:find("%S") then return text end
    end
end

-- 正文已可读时，原版还可能重排分行和按钮。等目标稳定，再交给原生核实并点击一次。
local function settled(d, reply, now)
    local target
    for _, button in ipairs(d.buttons or {}) do
        local id = button.control_id
        if (reply.action == "yes" and id == 6) or (reply.action == "next" and (id == 8193 or id == 1)) then
            if target or not button.game_x or not button.game_y or not button.width or not button.height then
                reply.still = nil
                return false
            end
            target = button
        end
    end
    if not target then reply.still = nil; return false end
    local x, y = target.game_x + target.width / 2, target.game_y + target.height / 2
    local lines = table.concat(d.lines, "\n")
    if not reply.still or reply.x ~= x or reply.y ~= y or reply.lines ~= lines then
        reply.x, reply.y, reply.lines, reply.still = x, y, lines, now
    end
    return now - reply.still >= 0.25
end

-- 只有原生明确未派发时才允许重新申请。派发后不论是否见到窗口，都不能补点。
local function dispatch(ctx, s, action)
    local player, now = ctx.game.player, ctx.tick.time
    if now - s.start > 8 then
        if s.sent then return nil, action and "npc_reply_unconfirmed" or "npc_page_missing" end
        return nil, s.reason or "npc_dispatch_unconfirmed"
    end
    if s.sent then return true end
    if s.pending then
        local slot = player.status().slots.transaction
        if slot.feedback_session_id ~= ctx.tick.script_id then return end
        if not slot.dispatched and slot.effect ~= "rejected" then return end
        player.stop("owned")
        s.pending = nil
        if slot.dispatched then
            s.sent = true
            ctx.game.log(("组队 NPC %d 已派发 %s，%.2f"):format(s.id, action or "talk", now))
            return true
        end
        if action and slot.reason == "npc_target_changed" and slot.dispatched == false then
            -- 原生在按下前复核时发现目标变化。废弃旧按钮，下一拍仍须是同一 NPC、同窗、同正文，
            -- 重新观察稳定的分行与按钮。沿用原对话期限，不重新交谈，不补点已派发的答复。
            s.still = nil
            ctx.game.log(("组队 NPC %d 答复未派发，重新核对当前页"):format(s.id))
        elseif slot.reason ~= "npc_talk_busy" and slot.reason ~= "input_busy" then
            return nil, slot.reason or "npc_rejected"
        end
        s.reason = slot.reason
        s.retry = now + 0.25
        return
    end
    if now < (s.retry or 0) or ctx.tick.control_release_pending then return end
    local ok, why
    if action then ok, why = player.npc_reply(s.id, action) else ok, why = player.npc_talk(s.id) end
    if ok then s.pending, s.reason = true, nil
    elseif why ~= "input_busy" then return nil, why end
end

function M.attach(ctx, q)
    local now, d = ctx.tick.time, ctx.game.dialog
    q.talk = function(id, result_received)
        local s = q.dialog
        if not s then
            if now < (q.cooldown or 0) then return end
            if d and d.dialog_open then return nil, "unexpected_dialog" end
            ctx.game.player.stop("owned")
            q.dialog = {id = id, start = now}
            return
        end
        if s.id ~= id or s.reply then return nil, "npc_changed" end
        local ok, why = dispatch(ctx, s)
        if not ok then return nil, why end
        -- 有些检查只有场景特效。须已确认派发，且没有出现或正在打开的对话；不把无窗口本身当结果。
        if result_received and not s.address and d and not d.dialog_open and not d.script_dialog_open
            and d.focused_talk_dialog_open == false and d.registered_talk_dialog_open == false then
            q.dialog, q.cooldown = nil, now + 0.65
            return nil, nil, true
        end
        if not d or not d.dialog_open then return end
        if d.npc_id ~= id then return nil, "unexpected_dialog" end
        local body = page(d)
        if not d.dialog_address or d.dialog_address == "" then return end
        if s.address and s.address ~= d.dialog_address then return nil, "dialog_changed" end
        s.address = d.dialog_address
        if not body then s.body = nil; return end
        if body ~= s.body then s.body, s.since = body, now; return end
        if now - s.since >= 0.12 then s.open = true; return body end
    end
    q.reply = function(action)
        local s = q.dialog
        if not s or not s.open then return nil, "npc_not_opened" end
        if not s.reply then s.reply = {id = s.id, action = action, start = now} end
        if action ~= s.reply.action then return nil, "reply_changed" end
        if not s.reply.pending and not s.reply.sent then
            if not d or not d.dialog_open or d.npc_id ~= s.id or d.dialog_address ~= s.address then
                return nil, "dialog_changed"
            end
            local body = page(d)
            if body and body ~= s.body then return nil, "dialog_changed" end
            if now - s.start > 8 then return nil, "npc_button_unstable" end
            if not body then s.reply.still = nil; return end
            if not settled(d, s.reply, now) then return end
        end
        local ok, why = dispatch(ctx, s.reply, action)
        if not ok then return nil, why end
        if not d then return end
        if d.dialog_open then
            local body = page(d)
            if d.npc_id ~= s.id or not body or body == s.body then s.next_body = nil; return end
            if body ~= s.next_body then s.next_body, s.since = body, now; return end
            if now - s.since < 0.12 then return end
        elseif d.focused_talk_dialog_open ~= false or d.registered_talk_dialog_open ~= false
            or d.script_dialog_open then return end
        q.dialog, q.cooldown = nil, now + 0.65
        return true
    end
end

return M
