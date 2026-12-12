-- 主控持有职业计划。加点在本会话完成；转职必须在所有动作会话终止后交给快捷服务。
local profession = require("lib.profession")
local receipt = require("lib.profession.growth_receipt")
local io_module = require("lib.io")
local protocol = require("lib.agent.protocol")
local config = require("lib.config")
local M = {}

function M.start(ctx, world)
    local root = ctx.state.bot_root
    local plan, reason = profession.new(root, world.character)
    if not plan then return nil, reason end
    plan.path = root .. "/growth-advance.receipt.lua"
    local previous, err = receipt.load(plan.path)
    if err then return nil, err end
    plan.previous = previous
    if previous then
        local rejected = config.read(root .. "/advance.rejected")
        plan.rejected = rejected and rejected.session == previous.session
    end
    local resume = ctx.advance_resume
    if resume and previous and previous.session == resume.session and previous.character_id == plan.character_id
        and previous.map_id == world.map_id and previous.scene_generation == world.scene_generation then
        plan.resume = previous.active_request
        if plan.resume and plan.resume.kind == "hunt" then plan.hunt = previous.hunt end
        io_module.event(ctx, "agent/advance", {job = previous.job, status = resume.status, reason = resume.reason})
    end
    return plan
end

-- 原生菜单必须退出全部动作会话；AP/SP 只需暂时放键，不为每次升级重建执行体。
local function release(ctx, sessions, exiting)
    local waiting = ctx.tick.control_release_pending
    for _, entry in pairs(sessions) do
        if entry.session_id then
            local status = ctx.tick.session_status(entry.session_id)
            if not status then return false, "session_unknown" end
            if not exiting then
                if not status.control_released then waiting = true end
            elseif status.status == "running" or status.status == "starting" then
                if not entry.stopping then
                    local ok, reason = ctx.plugins.stop(entry.session_id, "profession")
                    if not ok then return false, reason end
                    entry.stopping = true
                end
                waiting = true
            elseif not status.control_released then
                waiting = true
            else
                entry.session_id, entry.stopping, entry.next_at = nil, nil, nil
            end
        end
    end
    return not waiting, "release_pending"
end

local function handoff(ctx, state, world, job)
    local plan, actor = state.profession, world.character
    local request = {
        done = true, session = ctx.tick.script_id, character_id = actor.id, before = actor.job, job = job,
        level = actor.level, map_id = world.map_id, scene_generation = world.scene_generation,
        created_ms = os.time() * 1000, deadline_ms = ctx.bot_deadline_ms,
        active_request = state.active_request, hunt = state.hunt,
    }
    local saved, reason = receipt.record(plan.path, request)
    if not saved then return nil, reason end
    -- 文件只唤醒宿主，职业和身份取自已放键的主控终态。写失败时尚未派发。
    local path = ctx.state.bot_root .. "/advance.request"
    local file = io.open(path .. ".tmp", "wb")
    if file then
        local written = file:write(request.session, "\n")
        if file:close() and written and os.rename(path .. ".tmp", path) then
            request.active_request, request.hunt = nil, nil
            return request
        end
    end
    local _, err = receipt.clear(plan.path)
    return nil, err or "advance_publish_failed"
end

function M.step(ctx, state, world)
    local plan, actor = state.profession, world.character
    local report = {target_job = plan.target_job, job = actor and actor.job, level = actor and actor.level}
    ctx.state.profession_report = report
    if plan.previous then
        local previous = plan.previous
        local observed = world.ready and actor and actor.id == previous.character_id
        if observed and (actor.job == previous.job or (plan.rejected and actor.level > previous.level)) then
            local cleared, err = receipt.clear(plan.path)
            if not cleared then report.status, report.reason = "fault", err; return false end
            plan.previous = nil
        else
            report.status = plan.rejected and "rejected" or "unknown"
            report.reason, report.next_job = "advance_unconfirmed", previous.job
            return false
        end
    end
    local wants = profession.wants(ctx, plan, world)
    local exiting = wants and profession.due(plan, actor) ~= nil
    if wants and ((ctx.game.dialog and ctx.game.dialog.dialog_open) or (ctx.game.shop and ctx.game.shop.open)) then
        report.status, report.reason = "waiting", "window_blocked"
        return false
    end
    if not exiting and next(state.sessions) and (wants or plan.allocating) then
        local published, reason = ctx.shared.publish(protocol.ALLOCATION_TOPIC, true, protocol.STATE_TTL_MS, "role")
        if not published or not plan.allocating then
            plan.allocating = published
            report.status, report.reason = "waiting", reason or "release_pending"
            return published
        end
    end
    if wants then
        local released, reason = release(ctx, state.sessions, exiting)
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
        local request, err = handoff(ctx, state, world, result.job)
        if not request then report.status, report.reason = "fault", err; return false end
        ctx.state.force_publish = true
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
