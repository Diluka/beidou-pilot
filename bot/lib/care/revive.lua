-- 普通复活事务；何时发起与恢复哪个任务由调用方决定。
local M = {}

-- A request only owns the revive slot after the tick commits the intent.
-- Known pre-click rejection can be retried briefly while the dialog opens.
local waiting_for_window = {
    revive_dialog_unavailable = true,
    revive_ui_unavailable = true,
    revive_not_requestable = true,
    input_busy = true,
    transaction_input_busy = true,
}

function M.step(context, world, pending, allowed)
    local player = context.game.player
    local character = world.character
    if character and character.id ~= nil and character.id ~= pending.character_id then
        return false, "character_changed"
    end
    if world.ready and character and character.hp and character.hp > 0
        and character.id == pending.character_id and world.map_id and character.x and character.y then
        return true, "revived"
    end
    local now = world.now
    if pending.submitted then
        local status = player.status().slots.transaction
        if status.feedback_session_id == context.tick.script_id then
            if status.reason == "revive_request_dispatched"
                or (status.input_action == "revive" and status.dispatched and status.effect ~= "rejected") then
                pending.dispatched = true
            elseif not pending.dispatched and status.dispatched == false and status.effect == "rejected" then
                if waiting_for_window[status.reason] then
                    pending.reason = status.reason
                    pending.submitted = nil
                else
                    return false, status.reason or "revive_request_rejected"
                end
            end
        end
    end
    if pending.dispatched then
        if now - pending.started_at >= 10 then return false, "revive_not_confirmed" end
        return nil, "waiting_for_revive_confirmation"
    end
    -- 本拍的反馈可能刚把 submitted 清空；撤销授权后不能随即重试。
    if not pending.submitted and not allowed then return false, "revive_disabled" end
    if now - pending.started_at >= 3 then
        -- 同一会话的新命令可以重查窗口；已受理但没有回执的请求仍须防重放。
        pending.retryable = not pending.submitted
        return false, pending.reason or "revive_not_confirmed"
    end
    if not pending.submitted and world.ready and character and character.hp == 0
        and character.id == pending.character_id and (not pending.retry_at or now >= pending.retry_at) then
        pending.retry_at = now + 0.2
        local ok, reason = player.revive()
        if ok then
            if reason == "already_requested" then return false, "revive_request_in_flight" end
            pending.submitted, pending.reason = true, nil
        elseif not waiting_for_window[reason] then
            return false, reason or "revive_request_rejected"
        else
            pending.reason = reason
        end
    end
    return nil, pending.reason or "reviving"
end

return M
