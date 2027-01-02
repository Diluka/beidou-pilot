local config = require("lib.config")
local io_module = require("lib.io")
local handoff = require("lib.agent.handoff")
local protocol = require("lib.lpq.protocol")
local team = require("lib.party_quest.team")
local M = {}
local required = { "lpq", "party", "coordination", "chat", "travel" }
local full_run = { "hunt", "rewards" }

local function disabled(ctx, full)
    for _, key in ipairs(required) do
        if not config.enabled(ctx.state.bot_root, key) then return key .. "_disabled" end
    end
    if full then
        for _, key in ipairs(full_run) do
            if not config.enabled(ctx.state.bot_root, key) then return key .. "_disabled" end
        end
    end
end

local function binding(c, full)
    local roster, party = team.identity(c, 5)
    if not roster then return end
    return {
        roster = roster,
        party = party.id,
        generation = party.generation,
        leader = party.leader_id,
        actor = c.id,
        full = full,
    }
end

local function eligible(c) return c and c.level and c.level >= 35 and c.level <= 50 and c.hp and c.hp > 0 end

function M.signup(ctx, state)
    local c, w = ctx.game.character, ctx.game.world
    local b = binding(c, true)
    if not w.ready or w.map_id ~= protocol.lobby or not b or b.leader ~= c.id then return nil, "lpq_leader_required" end
    if ctx.handoff_idle or state.lpq or state.maintenance and state.maintenance.handoff then return nil, "busy" end
    local reason = disabled(ctx, true)
    if reason then return nil, reason end
    if not eligible(c) then return nil, "lpq_level" end
    if not c.on_ground or not ctx.game.scene.players_complete then return nil, "lpq_not_ready" end
    b.signup, b.bot_leader, b.scene, b.map = true, true, w.scene_generation, w.map_id
    return b
end

-- 大厅只记准备和反悔。关内重新读取本人身份；副房没有独立分工，领奖图也不能推断此前事务。
function M.entered(ctx, state, world)
    if not world.ready or not world.map_id then return end
    local map, prior, c = world.map_id, state.lpq_entry, ctx.game.character
    state.lpq_inside = map >= 922010000 and map <= 922011100
    if not state.lpq_inside and map ~= protocol.lobby then
        state.lpq_entry = nil
        return
    end
    if state.lpq or not c or c.id ~= state.condition.actor or not c.hp or c.hp <= 0 then return end
    if ctx.handoff_idle and (map == protocol.lobby or ctx.handoff_idle ~= "resident") then return end
    if map ~= protocol.lobby and (map < protocol.first or map > 922010900 or map % 100 ~= 0) then return end
    local b = binding(c, true)
    if not b then return end
    if prior and prior.cancelled and team.matches(c, prior, 5) then b.cancelled = true end
    if map == protocol.lobby then
        state.lpq_entry = b
        return
    end
    state.lpq_entry = nil
    if b.cancelled then
        state.pq_stopped = true
        return
    end
    if disabled(ctx, true) then
        if map ~= protocol.map or disabled(ctx, false) then return end
        b.full = false
    end
    b.scene, b.map, b.bot_leader = world.scene_generation, map, b.leader == c.id
    return b
end

local function report(ctx, progress)
    local last = ctx.state.lpq
    ctx.state.lpq = progress
    if
        not last
        or last.phase ~= progress.phase
        or last.map_id ~= progress.map_id
        or last.passes ~= progress.passes
        or last.wrong ~= progress.wrong
        or last.clear ~= progress.clear
        or last.reason ~= progress.reason
    then
        ctx.state.force_publish = true
        io_module.event(ctx, "agent/lpq", progress)
    end
end

function M.begin(ctx, state, binding)
    local session = {}
    if binding.full then binding.catalog = ctx.condition_catalog end
    state.lpq_entry = nil
    state.lpq = { binding = binding, session = session, start = ctx.tick.time }
    state.sessions["agent:lpq"] = session
    state.profession.refuge, state.profession.landing = nil, nil
    report(ctx, { map_id = binding.map, phase = "starting", leader = binding.leader })
end

function M.stop(ctx, state, reason)
    local id = state.lpq.session.session_id
    local b = state.lpq.binding
    if b.signup and ctx.game.world.map_id == protocol.lobby and (reason == "cancelled" or reason == "superseded") then
        b.cancelled, state.lpq_entry = true, b
    end
    ctx.shared.publish("agent.lpq", false, 1000, "role")
    if id then
        local status = ctx.tick.session_status(id)
        if status and (status.status == "running" or status.status == "starting") then ctx.plugins.stop(id, reason) end
    end
    state.lpq, state.sessions["agent:lpq"] = nil, nil
    report(ctx, {
        map_id = ctx.game.world.map_id,
        phase = (reason == "lpq_passed" or reason == "lpq_rewarded") and "completed" or "stopped",
        reason = reason,
    })
end

function M.forward(ctx, state, message)
    local signal = protocol.parse(message.text)
    if not signal then return false end
    local run, w, c = state.lpq, ctx.game.world, ctx.game.character
    local b = run and run.binding or state.lpq_entry
    if not w.ready or not b or message.party_generation ~= b.generation or not team.matches(c, b, 5) then
        return true
    end
    if
        signal.kind == "check"
        and not run
        and b.leader ~= c.id
        and w.map_id == protocol.lobby
        and not disabled(ctx, true)
    then
        for _, peer in ipairs(ctx.game.scene.players or {}) do
            if peer.character_id == b.leader and peer.name == message.sender and eligible(c) then
                local f = require("lib.lpq.formation")
                local duty = f.duty(ctx.game)
                if duty and ctx.chat.party(f.report(duty), { source = "coordination" }) then b.cancelled = nil end
            end
        end
    elseif run and run.waiting and signal.kind == "ready" and w.map_id == protocol.lobby then
        local id = run.waiting[message.sender]
        if id then
            run.duties[id], run.waiting[message.sender] = signal.duty, nil
        end
    elseif run and run.session.session_id then
        signal.scene, signal.sender = w.scene_generation, message.sender
        ctx.events.publish("lpq.party", signal, { ttl_ms = 5000 })
    end
    return true
end

function M.step(ctx, state, read_source, session_id_for)
    local run, now = state.lpq, ctx.tick.time
    run.blocked_dialog = nil
    local b, session = run.binding, run.session
    local reason = disabled(ctx, b.full)
    if reason then return reason end
    if now - run.start >= (b.full and 48 or 45) * 60 then return "lpq_timeout" end
    if not ctx.game.world.ready then return end
    local c = ctx.game.character
    if not session.session_id and (not c or not c.party or c.party.status == "unknown" or not c.hp) then
        if now - run.start > 10 then return "lpq_entry_unconfirmed" end
        return
    end
    -- 主控先于执行者读取上拍的发言；转发或续租前必须确认仍是原队和原队长。
    if not team.matches(c, b, 5) then return "lpq_identity_changed" end
    if not session.session_id then
        if b.signup and ctx.game.world.map_id == protocol.first then
            b.signup, run.waiting = nil, nil
            b.map, b.scene, run.start = protocol.first, ctx.game.world.scene_generation, now
        end
        if ctx.game.world.scene_generation ~= b.scene or ctx.game.world.map_id ~= b.map then return "unexpected_map" end
        if now - run.start > 10 then return run.waiting and "lpq_member_not_ready" or "lpq_entry_unconfirmed" end
        if not run.yielded then
            run.yielded = true
            return
        end
        if not handoff.release(ctx, state.sessions) then return end
        if b.signup then
            local f = require("lib.lpq.formation")
            if not run.waiting then
                local duty = f.duty(ctx.game)
                if not duty then return "lpq_not_ready" end
                local present = {}
                for _, p in ipairs(ctx.game.scene.players) do
                    if p.character_id then present[p.character_id] = p.name end
                end
                run.waiting, run.duties = {}, { [c.id] = duty }
                for _, id in ipairs(c.party.member_ids) do
                    if id ~= c.id then
                        if not present[id] then return "lpq_missing_member" end
                        run.waiting[present[id]] = id
                    end
                end
                local ok, why = ctx.chat.party(protocol.check, { source = "coordination" })
                if not ok then return why end
                report(ctx, { map_id = b.map, phase = "check_party", leader = c.id })
                return
            end
            if next(run.waiting) then return end
            local _, why = f.assign(c.party.member_ids, run.duties, 1)
            if why then return why end
            run.waiting = nil
        end
        local source, why = read_source(ctx, "agent_lpq.lua")
        if not source then return why end
        state.leg = (state.leg or 0) + 1
        local id = session_id_for(ctx.tick.script_id .. "agent:lpq", state.leg)
        local started, err = ctx.plugins.start(id, source, ctx.plugin_package_root)
        if not started then return err or "lpq_start_failed" end
        session.session_id, b.worker = started, started
    else
        local status = ctx.tick.session_status(session.session_id)
        if not status then return "lpq_session_missing" end
        if status.reason == "script_failed" or status.status ~= "running" and status.status ~= "starting" then
            if not status.control_released then
                report(ctx, { map_id = ctx.game.world.map_id, phase = "waiting_release", reason = status.reason })
                return
            end
            return status.return_reason or status.reason or "lpq_session_ended"
        end
        local progress = status.accepted_return_reason
        if
            type(progress) == "table"
            and ctx.game.world.scene_generation == progress.scene
            and ctx.game.world.map_id == progress.map_id
        then
            if status.control_released then run.blocked_dialog = progress.blocked_dialog end
            if progress.say and progress.number ~= b.ack and now >= (run.next_chat or 0) then
                local ok, why = ctx.chat.party(progress.say, { source = "coordination" })
                if ok then
                    b.ack = progress.number
                elseif why ~= "chat_queue_full" then
                    return why
                end
                run.next_chat = now + 0.8
            end
            progress.say, progress.number = nil, nil
            report(ctx, progress)
        end
    end
    ctx.shared.publish("agent.lpq", b, 1000, "role")
end

return M
