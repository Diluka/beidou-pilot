-- 主控持有职业计划。加点在本会话完成；转职必须在所有动作会话终止后交给快捷服务。
local profession = require("lib.profession")
local defaults = require("defaults")
local receipt = require("lib.profession.growth_receipt")
local io_module = require("lib.io")
local protocol = require("lib.agent.protocol")
local config = require("lib.config")
local handoff = require("lib.agent.handoff")
local refuge = require("lib.agent.idle_refuge")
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
        if rejected and rejected.session == previous.session then
            plan.rejected = true
            -- 旧版只记录拒绝会话号。按原交接时间退让，重启不延长；游戏明确拒绝条件才等升级。
            if rejected.reason ~= "requirements_not_met" then
                plan.retry_at = previous.created_ms // 1000 + defaults.maintenance_retry_seconds
                plan.retry_tick = ctx.tick.time + (plan.retry_at - os.time())
            end
        end
    end
    local resume = ctx.advance_resume
    if handoff.matches(resume, previous, world) then
        plan.resume = previous.active_request
        plan.pet_reason = previous.pet_reason
        if plan.resume and plan.resume.kind == "hunt" then plan.hunt = previous.hunt end
        io_module.event(ctx, "agent/advance", {job = previous.job, status = resume.status, reason = resume.reason})
    end
    return plan
end

-- 转职菜单只能在所有执行体退出后打开。先借用调度器的避险移动，不能先停掉它。
local function ready_to_advance(ctx, state, world, report)
    local plan, actor = state.profession, world.character
    local data = ctx.scene and ctx.scene.terrain
    if data and data.status == "available" and data.monster_spawns and #data.monster_spawns == 0
        and world.monsters_complete and world.mobs and #world.mobs == 0 then
        plan.refuge, plan.landing = nil, nil
        return true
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
        plan.refuge = {kind = "advance_refuge", epoch = ctx.tick.script_id .. ":" .. ctx.tick.index,
            character_id = actor.id, map_id = world.map_id, scene_generation = world.scene_generation}
        plan.landing = nil
        return false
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
        request.epoch = ctx.tick.script_id .. ":" .. ctx.tick.index
        plan.landing = nil
        return false
    end
    return true
end

function M.step(ctx, state, world)
    local plan, actor = state.profession, world.character
    profession.refresh(plan)
    local report = {target_job = plan.target_job, job = actor and actor.job, level = actor and actor.level}
    ctx.state.profession_report = report
    if plan.receipt_error then
        report.status, report.reason = "fault", plan.receipt_error
        return false
    end
    if plan.previous then
        local previous = plan.previous
        local observed = world.ready and actor and actor.id == previous.character_id
        local retry = plan.retry_tick and ctx.tick.time >= plan.retry_tick
        if observed and (actor.job == previous.job or retry or (plan.rejected and actor.level > previous.level)) then
            local cleared, err = receipt.clear(plan.path)
            if not cleared then report.status, report.reason = "fault", err; return false end
            plan.previous = nil
        else
            report.status = plan.rejected and "rejected" or "unknown"
            report.reason = plan.retry_at and "advance_retry_wait" or plan.rejected and "requirements_not_met"
                or "advance_unconfirmed"
            report.next_job, report.retry_at = previous.job, plan.retry_at
            return false
        end
    end
    local wants = profession.wants(ctx, plan, world)
    local exiting = wants and profession.due(plan, actor) ~= nil
    if not exiting then plan.refuge, plan.landing = nil, nil end
    if wants and ((ctx.game.dialog and ctx.game.dialog.dialog_open) or (ctx.game.shop and ctx.game.shop.open)) then
        plan.refuge, plan.landing = nil, nil
        report.status, report.reason = "waiting", "window_blocked"
        return false
    end
    if exiting and not ready_to_advance(ctx, state, world, report) then return false end
    if not exiting and next(state.sessions) and (wants or plan.allocating) then
        local published, reason = ctx.shared.publish(protocol.ALLOCATION_TOPIC, true, protocol.STATE_TTL_MS, "role")
        if not published or not plan.allocating then
            plan.allocating = published
            report.status, report.reason = "waiting", reason or "release_pending"
            return published
        end
    end
    if wants then
        local released, reason = handoff.release(ctx, state.sessions, exiting and "profession")
        if not released then
            report.status, report.reason = "waiting", reason
            return true
        end
    end
    local result = profession.step(ctx, plan, world, wants)
    report.status, report.reason, report.next_job = result.status, result.reason, result.job
    if report.reason == "admission_unavailable" then
        report.reason = actor.job == plan.target_job and "at_target_job" or "awaiting_level"
    end
    if result.status == "advance" then
        local request, err = handoff.publish(ctx, state, world, "advance", plan, {job = result.job})
        if not request then report.status, report.reason = "fault", err; return false end
        return true, request
    end
    -- 确认后再看下一拍的剩余点数，避免在连续加点间反复启动执行体。
    local paused = result.block_dynamic or result.reason == "ap_confirmed" or result.reason == "skill_confirmed"
    if plan.allocating and not paused then
        ctx.shared.publish(protocol.ALLOCATION_TOPIC, false, protocol.STATE_TTL_MS, "role")
        plan.allocating = false
    end
    return paused
end

return M
