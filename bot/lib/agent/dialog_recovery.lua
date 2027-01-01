-- 常驻主控只收起无人使用的对话。业务是否成功仍由原流程核对，不能通过再选一次来恢复。
local config = require("lib.config")
local handoff = require("lib.agent.handoff")
local io_module = require("lib.io")
local maintenance = require("lib.agent.maintenance")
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
    if not (d and d.dialog_open) then
        worker.offered_dialog = nil
        if not job then return end
    end
    local closed = d and not d.dialog_open and not d.script_dialog_open
        and d.focused_talk_dialog_open == false and d.registered_talk_dialog_open == false
    -- 先让已占用动作槽的业务结算并撤槽；否则关闭请求会一直被同一主控自己的事务拒绝。
    local pet_scroll = worker.pet_window and worker.pet_window.scroll
    -- 续启从磁盘读回的换装收据没有 started，只核对结果，不占本次输入槽。
    local equip = worker.gear.state.pending
    local busy = state.kpq or state.lpq or state.condition.dead or worker.handoff or worker.receipt or worker.shop_identity
        or worker.feeding or worker.scroll and worker.scroll.sent or equip and equip.started
        or pet_scroll and pet_scroll.sent or state.profession.ap.ap_guard.pending or state.profession.sp.skill_allocator.pending
    -- 空授权不接管玩家对话；已提交的关窗仍等待派发结果，撤槽后不再重试。
    if not (job and job.pending) and not config.any_enabled(ctx.state.bot_root) then busy = true end
    local remote = not closed and not busy and maintenance.remote_active(ctx.state.bot_root)
    if not busy and not remote and not job and not state.rewards.window_blocked and not ctx.handoff_idle
        and maintenance.claim_dialog(worker, ctx, d) then return end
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
        maintenance.pause_route(worker)
        job = {attempts = 0, origin = state.targets_generation or world.scene_generation}
        state.recovery, state.targets_at = job, nil
    end
    local paused = ctx.shared.publish(protocol.DIALOG_TOPIC, true, protocol.STATE_TTL_MS, "role")
    local actor, shop = world.character, ctx.game.shop
    local id = d and d.npc_id and math.tointeger(d.npc_id)
    local address = d and d.dialog_address
    local usable = world.ready and actor and actor.id == state.condition.actor and actor.hp and actor.hp > 0
        and world.scene_generation and shop and shop.open == false and d and d.dialog_open and id and id > 0
        and (d.registered_talk_count == 1 or d.registered_talk_count == 0 and d.script_dialog_open ~= nil)
        and address and address ~= "" and d.focused_talk_dialog_open and d.focused_window
        and d.focused_window.type_name == "CUITalk" and d.focused_window.address == address and d.lines and #d.lines > 0
        and d.choices and (d.dialog_type == 0 and #d.choices == 0 or d.dialog_type == 4 and #d.choices > 0
            and d.button_layout_validation == "observed-cases-verified")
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
        and button.click_validation == (d.dialog_type == 4 and "not-covered" or "verified-observed-case")
    if not job.can_close then
        release(ctx, job)
        job.since, job.npc = nil, id
        return report(ctx, job, "waiting", "dialog_unverified")
    end
    local body = table.concat(d.lines, "\n")
    if job.address ~= address or job.npc ~= id or job.generation ~= world.scene_generation
        or job.body ~= body or job.kind ~= d.dialog_type then
        release(ctx, job)
        job.address, job.npc, job.generation = address, id, world.scene_generation
        job.body, job.kind, job.attempts, job.retry_at, job.since = body, d.dialog_type, 0, nil, nil
    end
    if remote then
        release(ctx, job)
        job.since = nil
        return report(ctx, job, "waiting", "remote_input")
    end
    if job.pending then
        local slot = ctx.game.player.status().slots.transaction
        local ours = slot.feedback_session_id == ctx.tick.script_id
        local dispatched = ours and slot.dispatched and slot.session_id == ctx.tick.script_id
            and slot.input_action == "npc_reply"
        if dispatched or ours and slot.effect == "rejected" or now - job.pending >= 2 then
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
