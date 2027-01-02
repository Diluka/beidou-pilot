-- 只有对话挡住当前任务时才结束。关窗与业务结果无关，不能通过再选一次来恢复。
local config = require("lib.config")
local handoff = require("lib.agent.handoff")
local io_module = require("lib.io")
local maintenance = require("lib.agent.maintenance")
local protocol = require("lib.agent.protocol")
local M = {}

local function report(ctx, job, phase, reason)
    local last = ctx.state.dialog_recovery
    if last and last.phase == phase and last.reason == reason and last.attempts == job.attempts
        and last.npc_id == job.npc and last.purpose == job.purpose then return end
    local value = {phase = phase, reason = reason, npc_id = job.npc, attempts = job.attempts, purpose = job.purpose}
    ctx.state.dialog_recovery, ctx.state.force_publish = value, true
    io_module.event(ctx, "agent/dialog_recovery", value)
end

local function release(ctx, job)
    if job.pending then
        ctx.game.player.stop("owned")
        job.pending = nil
    end
end

-- 只用来识别同窗重排。是否可点击仍由原生按当拍完整页面判定。
local function end_button(d)
    local target
    for _, button in ipairs(d.buttons or {}) do
        if button.control_id == 2 then
            if target or not button.game_x or not button.game_y or not button.width or not button.height then return end
            target = button
        end
    end
    return target
end

local function retry(job, now, rejected, reason)
    job.rejected, job.retry_at = rejected, now + 2
    job.recheck_at = rejected and reason == "npc_page_mismatch" and now + protocol.STATE_TTL_MS / 1000
end

local function occupied(state, worker)
    -- 先让已占用动作槽的业务结算并撤槽；否则关闭请求会一直被同一主控自己的事务拒绝。
    local pet_scroll = worker.pet_window and worker.pet_window.scroll
    -- 续启从磁盘读回的换装收据没有 started，只核对结果，不占本次输入槽。
    local equip = worker.gear.state.pending
    return state.condition.dead or worker.handoff or worker.receipt or worker.shop_identity or maintenance.trading(worker)
        or worker.feeding or worker.scroll and worker.scroll.sent or equip and equip.started
        or pet_scroll and pet_scroll.sent or state.profession.ap.ap_guard.pending or state.profession.sp.skill_allocator.pending
end

local categories = {"BOSS地图", "练级地图", "城镇地图", "活动跳跳坐牢地图"}

-- 仅决定是否先收件、保留当前菜单。目的地目录、实价与点击位置在放键后由宿主重新核对。
function M.travel_menu(ctx, state)
    local d, shop, worker = ctx.game.dialog, ctx.game.shop, state.maintenance
    if not (worker and d and d.dialog_open and d.npc_id == 9900001 and d.dialog_type == 4
        and d.focused_talk_dialog_open and d.dialog_address and d.dialog_address ~= "" and d.focused_window
        and d.focused_window.type_name == "CUITalk" and d.focused_window.address == d.dialog_address
        and (d.registered_talk_count == 1 or d.registered_talk_count == 0 and d.script_dialog_open)
        and d.lines and #d.lines > 0 and d.choices and #d.choices > 0 and shop and shop.open == false) then return false end
    if state.recovery or state.kpq or state.lpq or state.pq_guard or state.rewards.window_blocked or ctx.handoff_idle
        or occupied(state, worker) or not config.enabled(worker.root, "travel")
        or not config.enabled(worker.root, "paid_travel") then return false end

    local text = table.concat(d.lines):gsub("%s+", "")
    if text:find("BeiDou脚本中心", 1, true) then
        local found = false
        for _, choice in ipairs(d.choices) do
            if choice.link_id == 71 then
                if found or choice.text ~= "超级传送" then return false end
                found = true
            end
        end
        return found
    end
    if d.choices[1].text == categories[1] then
        if #d.choices ~= #categories then return false end
        for index, choice in ipairs(d.choices) do
            if choice.link_id ~= index - 1 or choice.text ~= categories[index] then return false end
        end
        return true
    end
    local listed = false
    for _, choice in ipairs(d.choices) do
        local label = choice.text:gsub("%s+", "")
        local price = label:gsub("适合%d+~%d+级玩家$", ""):match("^.+（(.-)金币）$")
        if not price then return false end
        local unit = price:gsub("^消耗", ""):match("^%d+(.*)$")
        if unit ~= "" and unit ~= "百" and unit ~= "千" and unit ~= "万" then return false end
        listed = listed or text:find(label, 1, true) ~= nil
    end
    return listed
end

-- 关窗没有自己的目标。只有正在等这一步的调用方能要求它执行。
function M.request(ctx, state)
    local quest = state.kpq or state.lpq
    if quest then
        local session = quest.session.session_id
        local status = session and ctx.tick.session_status(session)
        local progress = status and status.accepted_return_reason
        if status and status.control_released and type(progress) == "table" and progress.blocked_dialog
            and ctx.game.dialog and progress.blocked_dialog == ctx.game.dialog.dialog_address then return state.kpq and "kpq" or "lpq" end
        return
    end
    local worker = state.maintenance
    if worker.job and not worker.travel_menu and maintenance.allowed(worker) then
        if worker.dialog_wait or worker.job.close_menu then return worker.job.kind end
        if worker.pet_window and worker.report.pet_refuge == "window_blocked" then return worker.pet_window.operation.kind end
    end
    local request = state.follow and state.follow.leg or state.active_request
    if not request then return end
    for _, name in ipairs({"movement", "combat"}) do
        local fact = ctx.shared.read(protocol.state_topic(name))
        if fact and fact.session_id == state.sessions["agent:" .. name].session_id
            and fact.value.request_id == request.request_id and fact.value.reason == "dialog_open" then
            return name, true
        end
    end
end

function M.step(ctx, state, world, purpose, executor)
    local job, worker = state.recovery, state.maintenance
    if job and job.restart then return end
    local d, now = ctx.game.dialog, ctx.tick.time
    local open = protocol.dialog_open(d)
    local closed = protocol.dialog_closed(d)
    local busy = occupied(state, worker)
    -- 换令时若上一页正在关闭，沿用派发后的观察期，不能把它立刻当成新任务可复用的菜单。
    if not purpose and not closed and state.pending_command and job.retry_at and not job.rejected and now < job.retry_at then return end
    -- 停止后只收已提交的回执，不再重试或累计阻塞时间。
    if not (job and job.pending) and (not purpose or not config.any_enabled(ctx.state.bot_root)) then busy = true end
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
        job = {attempts = 0, closes = 0, origin = state.targets_generation or world.scene_generation, blocked = 0}
        state.recovery, state.targets_at = job, nil
    end
    -- 移动和战斗已自行放键，继续观察到达或目标消失，需求随之撤回。
    job.purpose, job.executor = purpose or job.purpose, executor
    local paused = ctx.shared.publish(protocol.DIALOG_TOPIC, not executor, protocol.STATE_TTL_MS, "role")
    local actor, shop = world.character, ctx.game.shop
    local id = d and d.npc_id and math.tointeger(d.npc_id)
    local address = d and d.dialog_address
    local ready = world.ready and actor and actor.id == state.condition.actor and actor.hp and actor.hp > 0
        and world.scene_generation and shop and shop.open == false and open
    if ready and address and id and (job.address ~= address or job.npc ~= id or job.generation ~= world.scene_generation) then
        job.address, job.npc, job.generation = address, id, world.scene_generation
        job.attempts, job.retry_at, job.blocked, job.observed = 0, nil, 0, nil
        job.closes, job.rejected, job.button, job.recheck_at = 0, nil, nil, nil
        -- 撤旧槽在本拍结束时生效，下一拍才能给新窗口提交关窗。
        if job.pending then
            release(ctx, job)
            job.can_close = false
            return report(ctx, job, "waiting", "release_pending")
        end
    end
    -- 原生端在移动和按下前定位唯一的结束控件并排除重叠。主控不再按文案、类型或采样标签筛页。
    job.can_close = ready and d.dialog_open and id and id > 0 and address and address ~= ""
        and d.focused_talk_dialog_open and d.focused_window and d.focused_window.address == address
        and d.focused_window.type_name == "CUITalk"
    -- 只有原窗口仍可观察的相邻样本能证明阻塞。长帧至多贡献一个状态有效期，
    -- 不把原版更新卡顿当成反复关窗无效；明确未派发的尝试也不算关过一次。
    if ready and job.observed then
        job.blocked = job.blocked + math.min(now - job.observed, protocol.STATE_TTL_MS / 1000)
    end
    job.observed = ready and now or nil
    if job.pending then
        local slot = ctx.game.player.status().slots.transaction
        local ours = slot.feedback_session_id == ctx.tick.script_id
        local dispatched = ours and slot.dispatched and slot.session_id == ctx.tick.script_id
            and slot.input_action == "npc_reply"
        local rejected = ours and slot.dispatched == false and slot.effect == "rejected"
        if dispatched or rejected or now - job.pending >= 2 then
            -- 无回执不等于未按下，保守占用一次关窗额度。
            if not rejected then job.closes = job.closes + 1 end
            release(ctx, job)
            retry(job, now, rejected, slot.reason)
            return report(ctx, job, "verifying", ours and slot.reason or "dispatch_unconfirmed")
        end
        return
    end
    -- 关窗后仍在同一层，或连续观测到无法定位、输入一直被拒，才允许重启。
    if ready and (job.closes >= 3 and now >= job.retry_at
        or job.blocked >= 10 and (not job.can_close or job.rejected)) then
        job.restart, job.can_close = true, false
        return report(ctx, job, "restart", "dialog_blocked")
    end
    if not job.can_close then return report(ctx, job, "waiting", "dialog_unverified") end
    local current = end_button(d)
    if job.retry_at and now < job.retry_at then
        -- 上次明确没按下，且结束控件已经重排，不必再等旧页的关窗效果。阻塞计时不重置。
        if not job.recheck_at or now < job.recheck_at then return end
        local old = job.button
        if not old or not current or old.game_x == current.game_x and old.game_y == current.game_y
            and old.width == current.width and old.height == current.height then return end
    end
    if not paused or not handoff.release(ctx, state.sessions) then
        return report(ctx, job, "waiting", "release_pending")
    end
    job.button = current
    local ok, reason = ctx.game.player.npc_reply(id, "close", address)
    job.attempts = job.attempts + 1
    if ok then
        job.pending = now
        report(ctx, job, "submitted")
    else
        retry(job, now, true, reason)
        report(ctx, job, "waiting", reason)
    end
end

return M
