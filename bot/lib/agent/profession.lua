-- 主控持有职业计划。加点在本会话完成；转职必须在所有动作会话终止后交给快捷服务。
local profession = require("lib.profession")
local receipt = require("lib.profession.growth_receipt")
local io_module = require("lib.io")
local protocol = require("lib.agent.protocol")
local config = require("lib.config")
local handoff = require("lib.agent.handoff")
local refuge = require("lib.agent.idle_refuge")
local pool = require("lib.agent.goal_pool")
local M = {}

function M.start(ctx, world)
    local root = ctx.state.bot_root
    local plan = profession.new(root, world.character)
    plan.path = root .. "/growth-advance.receipt.lua"
    local previous, err = receipt.load(plan.path)
    -- 成长模块故障时保留收据并阻止新动作，不要把常驻主控拖进反复重启。
    plan.receipt_error = plan.receipt_error or err
    if plan.receipt_error then return plan end
    plan.previous = previous
    if previous then
        local rejected = config.read(root .. "/advance.rejected")
        plan.rejected = rejected and rejected.session == previous.session
        -- 新实例只按当前职业规划。旧版仅记录会话号的明确拒绝也不再阻挡同级转职。
        if plan.rejected and not ctx.advance_resume and previous.character_id == world.character.id
            and rejected.reason ~= "requirements_not_met" then
            local cleared, reason = receipt.clear(plan.path)
            if not cleared then plan.receipt_error = reason end
            plan.previous = nil
        end
    end
    local resume = ctx.advance_resume
    if handoff.matches(resume, previous, world) then
        plan.resume, plan.suspended = previous.active_request, previous.suspended
        plan.pet_reason = previous.pet_reason
        if plan.resume and plan.resume.kind == "hunt" then plan.hunt = previous.hunt end
        io_module.event(ctx, "agent/advance", {job = previous.job, status = resume.status, reason = resume.reason})
    end
    return plan
end

-- 转职菜单只能在所有执行体退出后打开。先借用调度器的避险移动，不能先停掉它。
local function advance_stage(ctx, state, world, report)
    local plan, actor = state.profession, world.character
    local data = ctx.scene and ctx.scene.terrain
    if data and data.status == "available" and data.monster_spawns and #data.monster_spawns == 0
        and world.monsters_complete and world.mobs and #world.mobs == 0 then
        plan.refuge, plan.landing = nil, nil
        return "handoff"
    end
    report.status, report.reason = "waiting", "advance_refuge"
    if not config.enabled(ctx.state.bot_root, "refuge") then
        plan.refuge, plan.landing, report.reason = nil, nil, "refuge_disabled"
        return false
    end
    -- 无避险点时仍允许用户指定位置离开，停止命令也先让出移动控制。
    if state.active_request and state.active_request.kind == "navigate"
        or plan.resume_at and ctx.tick.time < plan.resume_at then
        plan.refuge, plan.landing = nil, nil
        return false
    end
    local request = plan.refuge
    if not request or request.map_id ~= world.map_id or request.scene_generation ~= world.scene_generation then
        plan.refuge, plan.landing = nil, nil
        return "refuge" -- 获选后才向调度器发起避险。
    end
    -- 调度会话退出时其共享事实随即撤销。只为放键交接保留已核实的落点，受击或移位即失效。
    if not plan.landing then
        local fact = ctx.shared.read(protocol.REFUGE_TOPIC)
        local scheduler = state.sessions["agent:scheduler"]
        if not fact or not scheduler or fact.session_id ~= scheduler.session_id
            or fact.value.epoch ~= request.epoch then return false end
        report.refuge = fact.value.reason
        if not fact.value.ready then return false end
        plan.landing = fact.value
    end
    local point = plan.landing
    if not actor.hp or actor.x ~= point.x or actor.y ~= point.y or actor.hp < point.hp
        or not refuge.safe_here(ctx, world, point) then
        plan.refuge, plan.landing = nil, nil
        return "refuge"
    end
    return "handoff"
end

local function inspect(ctx, plan, world)
    if plan.receipt_error then return {status = "fault", reason = plan.receipt_error} end
    if plan.previous then
        local previous, actor = plan.previous, world.character
        local observed = world.ready and actor and actor.id == previous.character_id
        if observed and (actor.job == previous.job or (plan.rejected and actor.level > previous.level)) then
            local cleared, err = receipt.clear(plan.path)
            if not cleared then return {status = "fault", reason = err} end
            plan.previous = nil
        else
            return {status = plan.rejected and "rejected" or "unknown", reason = "advance_unconfirmed",
                next_job = previous.job}
        end
    end
    return profession.inspect(ctx, plan, world)
end

local function confirmed(reason)
    return reason == "ap_confirmed" or reason == "skill_confirmed"
end

function M.offer(ctx, state, world)
    local plan, actor = state.profession, world.character
    profession.refresh(plan)
    local result = inspect(ctx, plan, world)
    local report = {target_job = plan.target_job, job = actor and actor.job, level = actor and actor.level,
        status = result.status, reason = result.reason, next_job = result.job or result.next_job}
    ctx.state.profession_report = report
    local function offer(id, priority, blocked)
        if not priority then pool.remove(state.pool, id); return end
        local goal = pool.offer(state.pool, id, priority, blocked)
        goal.owner = "growth"
        return goal
    end
    local window = (ctx.game.dialog and ctx.game.dialog.dialog_open) or (ctx.game.shop and ctx.game.shop.open)
    if not result.job or window then
        plan.refuge, plan.landing = nil, nil
    end
    if window and (result.job or result.ap or result.sp) then
        report.status, report.reason = "waiting", "window_blocked"
    end
    local stage = result.job and not window and advance_stage(ctx, state, world, report)
    if stage ~= "handoff" then plan.releasing = nil end
    local advance = offer("growth:advance", result.job and (plan.releasing and 0 or 30), not stage)
    if advance then advance.stage, advance.job = stage, result.job end
    offer("growth:ap", result.pending == "ap" and 0 or result.ap and 35, not result.pending and window)
    offer("growth:sp", result.pending == "sp" and 0 or result.sp and 40, not result.pending and window)
    local release = plan.allocating and not result.pending and (window or not (result.ap or result.sp))
    offer("growth:release", (release or confirmed(result.reason)) and 0)
end

function M.step(ctx, state, world, id)
    local plan, report = state.profession, ctx.state.profession_report
    if id == "growth:advance" then
        local goal = state.pool.goals[id]
        if goal.stage == "refuge" then
            plan.refuge = {kind = "advance_refuge", epoch = ctx.tick.script_id .. ":" .. ctx.tick.index,
                character_id = world.character.id, map_id = world.map_id, scene_generation = world.scene_generation}
            return false
        end
        local released, reason = handoff.release(ctx, state.sessions, "profession")
        plan.releasing = not released
        if not released then report.status, report.reason = "waiting", reason; return true end
        report.status, report.reason = "advance", "job_advancement_due"
        local request, err = handoff.publish(ctx, state, world, "advance", plan, {job = goal.job})
        if not request then report.status, report.reason = "fault", err; return false end
        return true, request
    end
    local paused = confirmed(report.reason)
    if id ~= "growth:release" then
        local kind = id == "growth:ap" and "ap" or "sp"
        local pending = plan.ap.ap_guard.pending or plan.sp.skill_allocator.pending
        if next(state.sessions) and (not pending or plan.allocating) then
            local published, reason = ctx.shared.publish(protocol.ALLOCATION_TOPIC, true, protocol.STATE_TTL_MS, "role")
            if not published or not plan.allocating then
                plan.allocating = published
                report.status, report.reason = "waiting", reason or "release_pending"
                return published
            end
        end
        if not pending then
            local released, reason = handoff.release(ctx, state.sessions)
            if not released then report.status, report.reason = "waiting", reason; return true end
        end
        local result = profession.step(ctx, plan, world, kind)
        report.status, report.reason = result.status, result.reason
        -- 确认后再看下一拍的剩余点数，避免在连续加点间反复启动执行体。
        paused = result.block_dynamic or confirmed(result.reason)
    end
    if plan.allocating and not paused then
        ctx.shared.publish(protocol.ALLOCATION_TOPIC, false, protocol.STATE_TTL_MS, "role")
        plan.allocating = false
    end
    return paused
end

return M
