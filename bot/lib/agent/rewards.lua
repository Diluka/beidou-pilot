-- 只安排下一次签到或一个在线档位。是否可领以及实际到账都由快捷服务核对。
local config = require("lib.config")
local handoff = require("lib.agent.handoff")
local io_module = require("lib.io")
local receipt = require("lib.profession.growth_receipt")
local pool = require("lib.agent.goal_pool")
local M = {}

local TIERS = {10, 30, 60, 120, 240, 360, 480}
local function game_day(now)
    return (now + 8 * 3600) // 86400 -- 开发服按北京时间零点重置，不依赖 Wine 的时区。
end

function M.start(ctx, world)
    local root, now = ctx.state.bot_root, os.time()
    local plan = {
        character_id = world.character.id, path = root .. "/reward.receipt.lua",
        -- 续启时避免紧接上一次关窗触发 NPC 冷却（服务端要求间隔大于 500ms，os.time 精度为秒）。
        ready_at = now + 2,
    }
    local previous, err = receipt.load(plan.path)
    if err then plan.error = err; return plan end
    local path = root .. "/reward-state.lua"
    local saved, load_error = receipt.load(path)
    if load_error then plan.error = load_error; return plan end
    if not previous then plan.history = saved; return plan end

    local result = ctx.reward_resume
    if handoff.matches_actor(result, previous, world) then
        local same_scene = previous.map_id == world.map_id and previous.scene_generation == world.scene_generation
        if ctx.handoff_idle or result.reason == "cancelled" then
            plan.cancelled = previous.active_request
        elseif same_scene then
            plan.resume, plan.hunt = previous.active_request, previous.hunt
            plan.suspended = previous.suspended
        else
            plan.cancelled = previous.active_request
        end
        plan.pet_reason = previous.pet_reason
        -- 领取结果与窗口是否关闭是两件事。即使奖励已确认，也不能带着残留窗口恢复行走。
        plan.check_window = true
    else
        -- 普通重启不能还原旧目标，也不能把中断当成未发放。
        result = {status = "unknown", reason = "interrupted"}
    end
    local history = previous.history
    if not saved or saved.session ~= previous.session then
        -- 交接最多等待 30 秒，领取命令最长 150 秒。若未决动作可能落在新的一天，
        -- 仅保留这一项的未知结果，不能把昨天的累计时长和其他档位带过来。
        if result.status == "unknown" and result.reward_submitted ~= false and history.day ~= game_day(now)
            and game_day(previous.created_ms // 1000 + 180) == game_day(now) then
            history = {day = game_day(now), character_id = previous.character_id, online = {}}
            result = {status = "unknown", reason = result.reason}
        end
        history.session = previous.session
        history.last = {reward = previous.reward, tier = previous.tier, status = result.status, reason = result.reason,
            reward_submitted = result.reward_submitted,
            close_attempts = result.close_attempts, close_error = result.close_error}
        local deferred = result.status == "rejected" or (result.status == "unknown" and result.reward_submitted == false)
        local retry = deferred and result.reason ~= "insufficient_time" and now + 300 or nil
        if previous.reward == "daily" then
            history.daily, history.daily_retry = result.status, retry
        else
            history.online_retry = retry
            if result.online_minutes then
                history.minutes, history.observed_at = result.online_minutes, now
                for _, tier in ipairs(result.claimed_tiers or {}) do
                    local slot = tostring(tier)
                    history.online[slot] = history.online[slot] or "already_claimed"
                end
            end
            if not deferred then history.online[tostring(previous.tier)] = result.status end
        end
        io_module.event(ctx, "agent/reward", history.last)
        -- 上一份进度随交接收据一起保存。新进度落盘后才清收据，写入中断也不会丢掉未决项。
        if saved then
            local cleared, reason = receipt.clear(path)
            if not cleared then plan.error = reason; return plan end
        end
        local written, reason = receipt.record(path, history)
        if not written then plan.error = reason; return plan end
        saved = history
    end
    plan.history = saved
    local cleared, reason = receipt.clear(plan.path)
    if not cleared then plan.error = reason end
    return plan
end

function M.window_open(game)
    local dialog = game.dialog
    return (dialog and (dialog.dialog_open or dialog.script_dialog_open or dialog.focused_talk_dialog_open
        or dialog.registered_talk_dialog_open)) or (game.shop and game.shop.open)
end

local function inspect(ctx, state, world)
    local plan, actor, now = state.rewards, world.character, os.time()
    local report = {status = "waiting", handoff_idle = ctx.handoff_idle}
    ctx.state.rewards_report = report
    if plan.error then report.status, report.reason = "fault", plan.error; return false end
    if not ctx.handoff_idle and not config.enabled(ctx.state.bot_root, "rewards") then
        report.status = "disabled"
        return false
    end
    if state.pq_guard then
        report.status, report.reason = "disabled", state.pq_guard
        return false
    end
    local history, day = plan.history, game_day(now)
    if not history or history.day ~= day or history.character_id ~= plan.character_id then
        history = {day = day, character_id = plan.character_id, online = {}}
        plan.history = history
    end
    report.daily, report.online, report.last = history.daily, history.online, history.last
    report.online_minutes = history.minutes
    if ctx.handoff_idle then report.reason = "handoff_idle"; return false end
    local daily = not history.daily and 0 or history.daily_retry
    local tier, online
    for _, minutes in ipairs(TIERS) do
        if not history.online[tostring(minutes)] then tier = minutes; break end
    end
    if tier then
        -- 菜单给的是账号今日累计值，不能拿本次 Bot 的运行时长代替。
        online = history.online_retry or 0
        if history.minutes then online = math.max(online, history.observed_at + (tier - history.minutes) * 60) end
    end
    if daily and (daily <= now or not online or daily <= online) then
        report.reward, report.next_at = "daily", math.max(daily, plan.ready_at)
    elseif online then
        report.reward, report.tier, report.next_at = "online", tier, math.max(online, plan.ready_at)
    else
        report.status = "finished"
        return false
    end
    if now < report.next_at then return false end
    if not world.ready or not actor or actor.id ~= plan.character_id or not actor.hp or actor.hp <= 0 then
        report.reason = "character_unavailable"
        return false
    end
    if M.window_open(ctx.game) then
        report.reason = "window_blocked"
        return false
    end
    return daily and daily <= now, online and online <= now and tier
end

function M.offer(ctx, state, world)
    local daily, tier = inspect(ctx, state, world)
    local plan = state.rewards
    local function offer(id, priority, due)
        if not due then
            pool.remove(state.pool, id)
            if plan.releasing == id then plan.releasing = nil end
            return
        end
        local goal = pool.offer(state.pool, id, plan.releasing == id and 0 or priority)
        goal.owner = "rewards"
        if id == "rewards:online" then goal.tier = tier end
    end
    offer("rewards:daily", 250, daily)
    offer("rewards:online", 251, tier)
end

function M.step(ctx, state, world, id)
    local plan, report = state.rewards, ctx.state.rewards_report
    local tier = state.pool.goals[id].tier
    report.reward, report.tier = tier and "online" or "daily", tier
    local released, reason = handoff.release(ctx, state.sessions, "reward")
    plan.releasing = not released and id or nil
    if not released then report.reason = reason; return true end
    local request, err = handoff.publish(ctx, state, world, "reward", plan, {
        reward = report.reward, tier = tier, history = plan.history,
    })
    if not request then plan.error = err; report.status, report.reason = "fault", err; return false end
    report.status = "handoff"
    return true, request
end

return M
