local config = require("lib.config")
local io_module = require("lib.io")
local handoff = require("lib.agent.handoff")
local protocol = require("lib.lpq.protocol")
local team = require("lib.party_quest.team")
local M = {}
local required = { "lpq", "party", "coordination", "chat", "travel" }

local function disabled(ctx)
    for _, key in ipairs(required) do
        if not config.enabled(ctx.state.bot_root, key) then return key .. "_disabled" end
    end
end

-- 第七关只记本人和队伍身份。没有亲历这次进图，或停止后仍留在第八关，都不启动。
function M.entered(ctx, state, world)
    if not world.ready or not world.map_id then return end
    local prior = state.lpq_seven
    state.lpq_seven = nil
    state.lpq_inside = world.map_id == protocol.map or world.map_id == 922010900
    if world.map_id ~= 922010700 and world.map_id ~= protocol.map then return end
    if ctx.handoff_idle or state.lpq or disabled(ctx) then return end
    if world.map_id == 922010700 then
        local c = ctx.game.character
        local roster, party = team.identity(c, 5)
        if roster and c.id == state.condition.actor then
            state.lpq_seven = {
                roster = roster,
                party = party.id,
                generation = party.generation,
                leader = party.leader_id,
                actor = c.id,
            }
        end
    elseif prior then
        prior.scene = world.scene_generation
        return prior
    end
end

local function report(ctx, progress)
    local last = ctx.state.lpq
    ctx.state.lpq = progress
    if
        not last
        or last.phase ~= progress.phase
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
    state.lpq = { binding = binding, session = session, start = ctx.tick.time }
    state.sessions["agent:lpq"] = session
    report(ctx, { map_id = protocol.map, phase = "starting", leader = binding.leader })
end

function M.stop(ctx, state, reason)
    local id = state.lpq.session.session_id
    ctx.shared.publish("agent.lpq", false, 1000, "role")
    if id then
        local status = ctx.tick.session_status(id)
        if status and (status.status == "running" or status.status == "starting") then ctx.plugins.stop(id, reason) end
    end
    state.lpq, state.sessions["agent:lpq"] = nil, nil
    report(
        ctx,
        { map_id = ctx.game.world.map_id, phase = reason == "lpq_passed" and "completed" or "stopped", reason = reason }
    )
end

function M.forward(ctx, state, message)
    local signal = protocol.parse(message.text)
    if not signal then return false end
    local run = state.lpq
    if
        run
        and run.session.session_id
        and ctx.game.world.scene_generation == run.binding.scene
        and message.party_generation == run.binding.generation
    then
        signal.scene, signal.sender = run.binding.scene, message.sender
        ctx.events.publish("lpq.party", signal, { ttl_ms = 5000 })
    end
    return true
end

function M.step(ctx, state, read_source, session_id_for)
    local run, now = state.lpq, ctx.tick.time
    local b, session = run.binding, run.session
    local reason = disabled(ctx)
    if reason then return reason end
    if now - run.start >= 45 * 60 then return "lpq_timeout" end
    if not ctx.game.world.ready then return end
    if not session.session_id then
        if ctx.game.world.scene_generation ~= b.scene or ctx.game.world.map_id ~= protocol.map then
            return "unexpected_map"
        end
        if now - run.start > 10 then return "lpq_entry_unconfirmed" end
        local c = ctx.game.character
        if not c or not c.party or c.party.status == "unknown" or not c.hp then return end
        local roster, party = team.identity(c, 5)
        if
            roster ~= b.roster
            or party.id ~= b.party
            or party.generation ~= b.generation
            or party.leader_id ~= b.leader
            or c.id ~= b.actor
            or c.hp <= 0
        then
            return "lpq_identity_changed"
        end
        if not run.yielded then
            run.yielded = true
            return
        end
        if not handoff.release(ctx, state.sessions) then return end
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
        if type(progress) == "table" and ctx.game.world.scene_generation == b.scene then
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
