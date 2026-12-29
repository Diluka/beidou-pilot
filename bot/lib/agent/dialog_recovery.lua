-- 常驻主控只收起无人使用的对话。业务是否成功仍由原流程核对，不能通过再选一次来恢复。
local handoff = require("lib.agent.handoff")
local io_module = require("lib.io")
local protocol = require("lib.agent.protocol")
local M = {}

local function report(ctx, job, phase, reason)
    local last = ctx.state.dialog_recovery
    if last and last.phase == phase and last.reason == reason and last.attempts == job.attempts
        and last.npc_id == job.npc then return end
    local value = {phase = phase, reason = reason, npc_id = job.npc, attempts = job.attempts}
    ctx.state.dialog_recovery, ctx.state.force_publish = value, true
    io_module.event(ctx, "agent/dialog_recovery", value)
end

local function remote_active(root)
    -- Web 只在实际操作时续写，同一角色的多个观看窗口不阻止恢复。
    local file, _, code = io.open(root .. "/remote-input", "r")
    if not file then return code ~= 2 end -- 文件不存在表示尚无远控输入。
    local last = tonumber(file:read("l"))
    file:close()
    return not last or os.time() - last < 15
end

local function release(ctx, job)
    if job.pending then
        ctx.game.player.stop("owned")
        job.pending = nil
    end
end

function M.step(ctx, state, world)
    local job, worker = state.recovery, state.maintenance
    if not worker then return end
    local d, now = ctx.game.dialog, ctx.tick.time
    if not job and not (d and d.dialog_open) then return end
    local closed = d and not d.dialog_open and not d.script_dialog_open
        and d.focused_talk_dialog_open == false and d.registered_talk_dialog_open == false
    -- 副本、商店、登录引导与探索说明有专用的应答流程。交接收据先由原业务结算。
    local busy = state.kpq or state.condition.dead or worker.handoff or worker.receipt or worker.shop_identity
        or worker.feeding or worker.scroll and worker.scroll.sent or worker.gear.state.pending
        or d and (d.npc_id == 9000066 and worker.notice_generation ~= world.scene_generation
            or d.npc_id == 9010000 and ctx.agent_login and not worker.pet.done)
    if closed or busy then
        if job then
            release(ctx, job)
            report(ctx, job, closed and "closed" or "released")
            ctx.shared.publish(protocol.DIALOG_TOPIC, false, protocol.STATE_TTL_MS, "role")
            state.recovery, state.targets_at = nil, nil
        end
        return
    end

    if not job then
        job = {attempts = 0}
        state.recovery, state.targets_at = job, nil
    end
    local paused = ctx.shared.publish(protocol.DIALOG_TOPIC, true, protocol.STATE_TTL_MS, "role")
    local actor, shop = world.character, ctx.game.shop
    local id = d and d.npc_id and math.tointeger(d.npc_id)
    local address = d and d.dialog_address
    local usable = world.ready and actor and actor.id == state.condition.actor and actor.hp and actor.hp > 0
        and world.scene_generation and shop and shop.open == false and d and d.dialog_open and id and id > 0
        and (d.registered_talk_count == 0 or d.registered_talk_count == 1)
        and address and address ~= "" and d.focused_talk_dialog_open and d.focused_window
        and d.focused_window.address == address and d.lines and #d.lines > 0
        and (d.dialog_type == 0 or d.dialog_type == 4)
    local button
    if usable then
        for _, b in ipairs(d.buttons or {}) do
            if b.control_id == 2 then
                if button then button = nil; break end
                button = b
            end
        end
    end
    job.can_close = button and button.game_x ~= nil and button.game_y ~= nil
    if not job.can_close then
        release(ctx, job)
        job.since = nil
        return report(ctx, job, "waiting", "dialog_unverified")
    end
    local body = table.concat(d.lines, "\n")
    if job.address ~= address or job.npc ~= id or job.generation ~= world.scene_generation
        or job.body ~= body or job.kind ~= d.dialog_type then
        release(ctx, job)
        job.address, job.npc, job.generation = address, id, world.scene_generation
        job.body, job.kind, job.attempts, job.retry_at, job.since = body, d.dialog_type, 0, nil, nil
    end
    if remote_active(ctx.state.bot_root) then
        release(ctx, job)
        job.since = nil
        return report(ctx, job, "waiting", "remote_input")
    end
    if job.pending then
        local slot = ctx.game.player.status().slots.transaction
        local ours = slot.feedback_session_id == ctx.tick.script_id
        if ours and (slot.dispatched or slot.effect == "rejected") or now - job.pending >= 2 then
            release(ctx, job)
            job.retry_at = now + (job.attempts >= 3 and 30 or 2)
            return report(ctx, job, "verifying", ours and slot.reason or "dispatch_unconfirmed")
        end
        return
    end
    if job.retry_at and now < job.retry_at then return end
    -- 相同对话连续失败后先退让，重新采样，不持续点击或永久等待旧回执。
    if job.attempts >= 3 then job.attempts, job.since = 0, nil end
    if not job.since or job.x ~= button.game_x or job.y ~= button.game_y then
        job.x, job.y, job.since = button.game_x, button.game_y, now
        return report(ctx, job, "waiting", "settling")
    end
    if now - job.since < 1 then return end
    if not paused or not handoff.release(ctx, state.sessions) then
        return report(ctx, job, "waiting", "release_pending")
    end
    local ok, reason = ctx.game.player.npc_reply(id, "close", address)
    job.attempts = job.attempts + 1
    if ok then
        job.pending = now
        report(ctx, job, "submitted")
    else
        job.retry_at = now + (job.attempts >= 3 and 30 or 2)
        report(ctx, job, "waiting", reason)
    end
end

return M
