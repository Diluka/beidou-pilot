-- 主控只负责授权、原有目标交接、转发队聊和确认执行会话退出。
-- 同局只在原执行者已结束、放键且有安全进度时续接，不从头运行副本。
local config = require("lib.config")
local io_module = require("lib.io")
local handoff = require("lib.agent.handoff")
local protocol = require("lib.kpq.protocol")
local checkpoint = require("lib.kpq.checkpoint")
local M = {}

local city, first, exit = 103000000, 103000800, 103000890

local function disabled(ctx, exit_only)
    local required = exit_only and {"party", "travel"} or {"party", "coordination", "quest", "chat", "hunt", "travel", "rewards"}
    for _, key in ipairs(required) do
        if not config.enabled(ctx.state.bot_root, key) then return key .. "_disabled" end
    end
end

local function identity(c)
    local p = c and c.party
    if not p or p.status ~= "joined" or #p.member_ids < 3 or #p.member_ids > 4 then return end
    local ids, seen = {}, {}
    for _, id in ipairs(p.member_ids) do
        ids[#ids + 1] = math.tointeger(id)
        seen[id] = true
    end
    if not seen[p.leader_id] or not seen[c.id] then return end
    return table.concat(ids, ","), p
end

function M.signup(ctx, state)
    local c, w = ctx.game.character, ctx.game.world
    local roster, party = identity(c)
    if not w.ready or w.map_id ~= city or not roster or party.leader_id ~= c.id then return "kpq_leader_required" end
    if state.kpq or ctx.handoff_idle or state.maintenance and state.maintenance.handoff then return "busy" end
    if not c.level or c.level < 21 or c.level > 30 then return "kpq_level" end
    if not c.on_ground or not ctx.game.scene.players_complete then return "kpq_not_ready" end
    local present = {[c.id] = true}
    for _, other in ipairs(ctx.game.scene.players) do
        if other.character_id then present[other.character_id] = true end
    end
    for _, id in ipairs(party.member_ids) do if not present[id] then return "kpq_missing_member" end end
    for _, npc in ipairs(ctx.game.scene.npcs or {}) do
        if npc.template_id == 9020000 and npc.x and npc.y and (npc.x-c.x)^2 + (npc.y-c.y)^2 <= 200^2 then
            return disabled(ctx)
        end
    end
    return "kpq_approach_npc"
end

-- 首次启动只允许续接本客户端原有的副本。正常进场仍须亲历城内到首关的切图。
function M.entered(ctx, state, world)
    if not world.ready or not world.map_id then return end
    -- 会话停止、未获授权都不代表离场；切图缺读时保持上一张可信地图的限制。
    state.kpq_inside = world.map_id >= first and world.map_id <= 103000805 or world.map_id == exit
    local was_city, prior = state.kpq_city, state.kpq_city_actor
    state.kpq_city = world.map_id == city
    local actor, c = world.character, ctx.game.character
    local p = c and c.party
    state.kpq_city_actor = state.kpq_city and c and c.id == state.condition.actor and {id = c.id, party = p} or nil
    local entering = was_city and world.map_id == first
    if entering then
        ctx.game.log(("废都入场 场景%s 角色%s HP%s 队伍%s 代次%s 队长%s 人数%s"):format(
            world.scene_generation, actor and actor.id, actor and actor.hp, p and (p.id or p.status),
            p and p.generation, p and p.leader_id, p and p.member_ids and #p.member_ids))
        if state.kpq and state.kpq.binding.signup then state.kpq.entry_scene = world.scene_generation end
    end
    if was_city == nil and state.kpq_inside and world.map_id ~= exit and not ctx.handoff_idle then
        state.kpq_candidate = checkpoint.previous(ctx)
    end
    if state.kpq_candidate and (not state.kpq_inside or world.map_id == exit or disabled(ctx)) then
        M.stop(ctx, state, "kpq_recovery_forbidden")
    end
    if state.kpq or ctx.handoff_idle or not state.kpq_inside or world.map_id == exit then return end
    if not state.kpq_candidate and not entering then return end
    if disabled(ctx) then return end
    if entering and identity(prior) then
        -- 仅用城内本人和名册暂存跟随。首关核实原队身份之前，不启动执行者。
        return prior.party.leader_id ~= prior.id, nil, prior
    end
    if not actor or actor.id ~= state.condition.actor or not actor.hp or actor.hp <= 0 then return end
    local roster, party = identity(c)
    if not roster then return end
    if entering then return party.leader_id ~= actor.id end
    local id = state.kpq_candidate
    local old = ctx.tick.session_status(id)
    local record = old and checkpoint.match(ctx, old.accepted_return_reason, roster)
    if not record or record.controller == ctx.tick.script_id then
        state.kpq_candidate = nil
        return
    end
    local parent = ctx.tick.session_status(record.controller)
    if not parent or parent.status == "running" or parent.status == "starting" or not parent.control_released then return end
    if checkpoint.previous(ctx) ~= id then
        state.kpq_candidate = nil
        return
    end
    return true, id
end

function M.at_exit(ctx)
    return ctx.game.world.ready and ctx.game.world.map_id == exit
end

local function present(ctx, target)
    local scene = ctx.game.scene
    for _, player in ipairs(scene and scene.players or {}) do
        if player.name == target then return true end
    end
end

-- 关卡和奖励图不能跨图追人；退场图只允许通过内拉回城后再找人。
function M.exit_reason(ctx, command)
    if command.kind == "supply" or command.kind == "move" and command.move_kind == "map" then
        return "kpq_exit_forbidden"
    end
    if command.kind == "follow" and not present(ctx, command.target) then
        if not M.at_exit(ctx) then return "kpq_exit_forbidden" end
        if not config.enabled(ctx.state.bot_root, "travel") then return "travel_disabled" end
    end
end

function M.needs_return(ctx, request)
    return M.at_exit(ctx) and ctx.game.scene.players_complete and not present(ctx, request.target)
end

local function report(ctx, value)
    local last = ctx.state.kpq
    ctx.state.kpq = value
    if not last or value.phase ~= last.phase or value.map_id ~= last.map_id or value.passes ~= last.passes or value.clear ~= last.clear
        or value.coupons ~= last.coupons or value.wrong ~= last.wrong or value.reason ~= last.reason then
        ctx.state.force_publish = true
        io_module.event(ctx, "agent/kpq", value)
    end
end

function M.begin(ctx, state, previous, signup, old, city_actor)
    local actor = city_actor or ctx.game.character
    local binding = {actor = actor.id, started = ctx.tick.time}
    local run = {binding = binding, start = ctx.tick.time, session = {}}
    if M.at_exit(ctx) then
        -- 可以单独滞留在退场图。只授权这个角色、这次场景的回城，不重建原副本。
        binding.exit_scene, run.after_exit = ctx.game.world.scene_generation, previous
    else
        local roster, party = identity(actor)
        if city_actor then run.entry_scene = ctx.game.world.scene_generation end
        binding.party, binding.leader, binding.generation = party.id, party.leader_id, party.generation
        binding.roster, binding.signup, binding.catalog = roster, signup, ctx.condition_catalog
        run.previous = previous
        run.session.session_id, run.rejoining = old, old ~= nil
    end
    state.kpq, state.kpq_candidate = run, nil
    state.sessions["agent:kpq"] = state.kpq.session
    state.profession.refuge, state.profession.landing = nil, nil
    report(ctx, {map_id = ctx.game.world.map_id, phase = "starting", leader = binding.leader})
end

function M.stop(ctx, state, reason)
    local run = state.kpq
    local saved = state.kpq_candidate or run and not run.binding.exit_scene and (run.session.session_id or run.binding.resume_from)
    state.kpq_candidate = nil
    if saved and checkpoint.previous(ctx) == saved then
        if not checkpoint.remember(ctx, "") then ctx.game.log("废都续接记录清除失败") end
    end
    if not run then return end
    ctx.shared.publish("agent.kpq", false, 1000, "role")
    local id = run.session.session_id
    if id then
        local status = ctx.tick.session_status(id)
        if status and (status.status == "running" or status.status == "starting") then ctx.plugins.stop(id, reason) end
    end
    state.kpq, state.sessions["agent:kpq"] = nil, nil
    report(ctx, {map_id = ctx.game.world.map_id, phase = reason == "home" and "completed" or "stopped", reason = reason})
end

-- 其它客户端看到的队友等级可能失真。仅答复城内同队队长，不据此启动、切换或恢复目标。
local function confirm_level(ctx, sender)
    local c, w = ctx.game.character, ctx.game.world
    if not w.ready or w.map_id ~= city or ctx.handoff_idle or disabled(ctx) then return end
    local _, party = identity(c)
    if not party or party.leader_id == c.id or not c.level or c.level < 21 or c.level > 30
        or not c.hp or c.hp <= 0 or not ctx.game.scene.players_complete then return end
    for _, peer in ipairs(ctx.game.scene.players) do
        if peer.character_id == party.leader_id and peer.name == sender then
            ctx.chat.party(protocol.level_ready, {source = "coordination"})
            return
        end
    end
end

-- 是否识别为协议消息与当前角色有没有资格执行相互独立。
function M.forward(ctx, state, message)
    local signal = protocol.parse(message.text)
    if not signal then return false end
    local run = state.kpq
    if signal.kind == "check" and not run then
        confirm_level(ctx, message.sender)
    elseif run and run.waiting and signal.kind == "level_ready" then
        run.waiting[message.sender] = nil
    elseif run and run.session.session_id then
        -- 事件总线只允许浅层字段，直接转发解析结果，不再传一份原文。
        signal.sender, signal.scene = message.sender, ctx.game.world.scene_generation
        ctx.events.publish("kpq.party", signal, {ttl_ms = 5000})
    end
    return true
end

function M.step(ctx, state, read_source, session_id_for)
    local run, now = state.kpq, ctx.tick.time
    local binding, session = run.binding, run.session
    local reason = disabled(ctx, binding.exit_scene)
    if reason then return reason end
    local deadline = run.start + 2100
    if now > deadline then return "kpq_timeout" end
    if not ctx.game.world.ready then return end
    local c, world = ctx.game.character, ctx.game.world
    if run.entry_scene then
        if world.map_id ~= first or world.scene_generation ~= run.entry_scene then return "unexpected_map" end
        if checkpoint.waiting_identity(c, binding) then
            report(ctx, {map_id = first, phase = "waiting_identity", leader = binding.leader})
            return
        end
        if c.hp and c.hp <= 0 then return "kpq_identity_changed" end
        run.entry_scene, run.release_at = nil, now
    end
    local roster, party = identity(c)
    if binding.actor ~= c.id then return "character_changed" end
    if not binding.exit_scene and (not roster or binding.roster ~= roster or binding.party ~= party.id
        or binding.generation ~= party.generation or binding.leader ~= party.leader_id) then return "kpq_party_changed" end
    if not session.session_id then
        if now - (run.restart_at or run.release_at or run.start) > 10 then return run.waiting and "kpq_member_not_ready" or "kpq_release_timeout" end
        if not run.yielded then run.yielded = true; return end
        if not handoff.release(ctx, state.sessions) then return end
        if binding.signup and not binding.resume_from then
            if ctx.game.world.map_id ~= city then return "unexpected_map" end
            if not run.waiting then
                local names = {}
                for _, peer in ipairs(ctx.game.scene.players or {}) do
                    if peer.character_id then names[peer.character_id] = peer.name end
                end
                run.waiting = {}
                for _, id in ipairs(party.member_ids) do
                    if id ~= binding.leader then
                        if not names[id] then return "kpq_missing_member" end
                        run.waiting[names[id]] = true
                    end
                end
                local ok, why = ctx.chat.party(protocol.check, {source = "coordination"})
                if not ok then return why end
                report(ctx, {map_id = city, phase = "check_party", leader = binding.leader})
                return
            end
            if next(run.waiting) then return end
            run.waiting = nil
        end
        local source, why = read_source(ctx, "agent_kpq.lua")
        if not source then return why end
        state.leg = (state.leg or 0) + 1
        local id = session_id_for(ctx.tick.script_id .. "agent:kpq", state.leg)
        local started, err = ctx.plugins.start(id, source, ctx.plugin_package_root)
        if not started then return err or "kpq_start_failed" end
        session.session_id, binding.worker = started, started
        if not binding.exit_scene and not checkpoint.remember(ctx, started) then
            ctx.game.log("废都执行者编号未保存，重启主控后不能续接")
        end
    else
        local status = ctx.tick.session_status(session.session_id)
        if not status then return "kpq_session_missing" end
        local progress = status.accepted_return_reason
        local ended = status.status ~= "running" and status.status ~= "starting"
        local interrupted = status.reason == "script_error" or status.reason == "tick_overrun"
            or status.reason == "cancelled" or status.return_reason == "manager_ended"
            or status.return_reason == "puzzle_route_timeout" or status.return_reason == "final_unknown_floor"
            or status.return_reason == "nella_approach_timeout" or status.return_reason == "input_busy"
        if run.rejoining or interrupted then
            local saved = checkpoint.match(ctx, progress, roster)
            if not saved then return "kpq_recovery_unconfirmed" end
            if not ended or not status.control_released or ctx.tick.control_release_pending then
                report(ctx, {map_id = progress.map_id, phase = "waiting_release", reason = status.reason})
                return
            end
            if not interrupted then return "kpq_recovery_forbidden" end
            if run.restart_at and now - run.restart_at < 10 then return "kpq_recovery_failed" end
            binding.resume_from, binding.started = session.session_id, saved.started
            run.start, run.restart_at, run.rejoining = saved.started, now, nil
            session.session_id, binding.worker = nil, nil
            report(ctx, {map_id = progress.map_id, phase = "resuming", reason = status.reason, goal = progress.goal})
            return
        end
        local failed = status.reason == "script_failed" or status.status == "failed"
        if failed and ctx.game.world.map_id == first and not run.warned then
            -- 阻塞弹窗可能很久才释放。由主控报错，不让已失败的副本脚本再发进度或重做交易。
            local sharing = ctx.state.kpq.phase == "wait_coupon_result" or ctx.state.kpq.phase == "share_coupons"
            local text = sharing and protocol.coupon_stopped or "我的首关任务出错停了，请检查我的任务状态。"
            local ok, why = ctx.chat.party(text, {source = "coordination"})
            run.warned = ok or why ~= "chat_queue_full"
        end
        -- 原版事务尚未释放时，运行时仍可能对外显示 running，不能再使用上次成功的进度或发言。
        if not status.control_released and failed then
            report(ctx, {map_id = ctx.game.world.map_id, phase = "waiting_release",
                reason = status.return_reason or status.reason or "kpq_session_failed"})
            return
        end
        if ended then
            if not status.control_released then return end
            -- 队长可能仍在领奖，城里没有通往奖励图的普通门户。只为本局原队友保留重逢窗口；
            -- 随原请求交接，避免城内在线领奖续启后立即跨图找人。
            local previous = run.previous
            if not run.after_exit and status.return_reason == "home" and previous and previous.kind == "follow" then
                for _, id in ipairs(party.member_ids) do
                    if id == previous.target_id then
                        previous.regroup = {party = party.id, generation = party.generation,
                            scene = ctx.game.world.scene_generation, deadline = deadline}
                        break
                    end
                end
            end
            return status.return_reason or status.reason or "kpq_session_ended"
        end
        if type(progress) == "table" and progress.map_id == ctx.game.world.map_id then
            if progress.say and progress.number ~= binding.ack and now >= (run.next_chat or 0) then
                local ok, why = ctx.chat.party(progress.say, {source = "coordination"})
                if ok then binding.ack = progress.number
                elseif why ~= "chat_queue_full" then return why end
                run.next_chat = now + 0.8
            end
            progress.say, progress.number, progress.checkpoint = nil, nil, nil
            report(ctx, progress)
        end
    end
    ctx.shared.publish("agent.kpq", binding, 1000, "role")
end

return M
