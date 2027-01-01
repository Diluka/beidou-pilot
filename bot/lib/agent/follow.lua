-- 一个持续指令只保存要跟谁。移动段、找人授权和回信都只在当前主控、当前场景内有效。
local config = require("lib.config")
local defaults = require("defaults")
local find = require("lib.navigation.find_player")
local routes = require("lib.navigation.query")
local maintenance = require("lib.agent.maintenance")
local io_module = require("lib.io")
local protocol = require("lib.agent.protocol")
local M = {}

function M.validate(context, target)
    if not target or target == "" or #target > 64 or target:find("[%c%s]") or not utf8.len(target) then
        return "invalid_follow_target"
    end
    local actor = context.game.character
    if not context.game.world.ready or not actor.id or not actor.name then return "character_unavailable" end
    if actor.name == target then return "follow_self" end
end

local function phase(context, state, name, reason)
    local report = state.follow_report
    if report.phase == name and report.reason == reason then return end
    report.phase, report.reason = name, reason
    state.targets_at = nil
    io_module.event(context, "agent/follow", report)
end

function M.start(context, state, request)
    state.active_request = request
    state.follow = {}
    state.follow_report = {request_id = request.request_id, target = request.target, target_id = request.target_id}
    phase(context, state, "starting")
end

local function discard_trip(job)
    if job.trip and job.trip.query then routes.cancel(job.trip.query) end
    job.trip, job.missing = nil, nil
end

function M.withdraw(job)
    discard_trip(job)
    if job.query then find.cancel(job.query) end
    job.query, job.same_map_at = nil, nil
end

function M.stop(context, state, reason, suspended)
    if state.follow then M.withdraw(state.follow) end
    if suspended and not state.follow_report then
        state.follow_report = {request_id = suspended.request_id, target = suspended.target, target_id = suspended.target_id}
    end
    state.follow = nil
    phase(context, state, "stopped", reason)
end

local function new_leg(context, state, kind, world)
    state.leg = (state.leg or 0) + 1
    local leg = {
        kind = kind, request_id = context.tick.script_id .. "-follow-" .. state.leg, version = protocol.VERSION,
        map_id = world.map_id, scene_generation = world.scene_generation,
    }
    state.follow.leg = leg
    return leg
end

-- 返回错误才结束整次跟随。等待时主控不进入空闲避险；移动执行体独占按键。
function M.step(context, state, world, status)
    local job, request, report = state.follow, state.active_request, state.follow_report
    local now, scene = context.tick.time, context.game.scene
    local leg = job.leg
    if not world.ready or not world.map_id or not world.scene_generation or not world.character then
        job.missing = nil
        return
    end
    if world.character.id ~= request.character_id then return "character_changed" end
    local player
    for _, p in ipairs(scene.players or {}) do
        if p.name == request.target then
            if player or (request.target_id and p.character_id and p.character_id ~= request.target_id) then
                return "target_changed"
            end
            player = p
        end
    end

    -- 跨图时先等 movement 确认实际落点和放键，不把切图本身当作到达回执。
    local result = leg and status and status.request_id == leg.request_id and status
    local failed = result and (result.state == "failed" or result.state == "cancelled")
    local changed = job.map_id ~= world.map_id or job.generation ~= world.scene_generation
    if failed and (leg.kind == "navigate" or not changed) then
        return result.reason ~= "" and result.reason or result.state
    end
    if leg and leg.kind == "navigate" then
        if result and result.state == "done" then
            if world.map_id ~= leg.target_map_id or world.scene_generation == leg.scene_generation then
                return "portal_result_unconfirmed"
            end
        elseif not player or world.map_id ~= leg.map_id then
            return
        end
        job.leg, leg, report.goal = nil, nil, nil
    end
    if changed then
        M.withdraw(job)
        report.goal = nil
        job.leg, leg = nil, nil
        job.map_id, job.generation, report.map_id = world.map_id, world.scene_generation, world.map_id
    end

    if player then
        M.withdraw(job)
        report.goal = nil
        if not player.character_id or not player.x or not player.y then
            phase(context, state, "waiting_observation")
            return
        end
        -- 中转后只有亲眼重新见到同一个人，才结束这次追赶的付费限制。
        request.regroup, request.no_teleport = nil, nil
        request.target_id, report.target_id = player.character_id, player.character_id
        if not leg then
            leg = new_leg(context, state, "follow", world)
            leg.target, leg.target_id = request.target, player.character_id
            leg.stop_distance, leg.follow_distance = defaults.stop_distance, defaults.follow_distance
        end
        local fact = context.shared.read(protocol.state_topic("movement"))
        local movement = fact and fact.value
        local current = movement and movement.request_id == leg.request_id and movement.phase
        phase(context, state, (current == "holding" or current == "waiting_observation") and current or "tracking")
        return
    end

    if scene.players_complete ~= true or not scene.players then
        -- 名单缺样时撤下路线和消费计划。已发的找人请求仍有效，撤单重查反会触发同名保护。
        discard_trip(job)
        report.goal = nil
        phase(context, state, "waiting_observation")
        return
    end
    local regroup = request.regroup
    if regroup then
        local party = context.game.character.party
        if now < regroup.deadline and world.scene_generation == regroup.scene and party
            and party.id == regroup.party and party.generation == regroup.generation then
            phase(context, state, "waiting_party")
            return
        end
        request.regroup = nil
    end
    if job.same_map_at then
        if now - job.same_map_at >= 30 then return "same_map" end
        return
    end
    if not job.trip and not job.query then
        -- 首次超过状态有效期的空档不计缺席。持续低频回调时，每次完整观察最多计一个有效期。
        local missing = job.missing or {last = now, elapsed = 0}
        local gap, ttl = now - missing.last, protocol.STATE_TTL_MS / 1000
        if gap <= ttl or missing.slow then missing.elapsed = missing.elapsed + math.min(gap, ttl) end
        missing.last, missing.slow = now, gap > ttl
        job.missing = missing
        if missing.elapsed < 1 then
            phase(context, state, "waiting_observation")
            return
        end
        job.missing = nil
    end
    job.leg = nil
    if not config.enabled(context.state.bot_root, "travel") then return "travel_disabled" end
    if not job.trip and not job.query then
        local query, reason = find.new(context, request.target)
        if not query then return reason end
        job.query = query
        phase(context, state, "locating")
        return
    end
    if job.query then
        local goal, reason = find.poll(context, job.query)
        if reason == "pending" then
            phase(context, state, job.trip and "confirming" or "locating")
            return
        end
        job.query = nil
        if reason == "same_map" then
            job.trip, job.same_map_at, report.goal = nil, now, nil
            phase(context, state, "waiting_observation")
            return
        end
        if not goal then return reason end
        if job.trip and goal == job.trip.target then
            -- 路线查询期间目标可能已离开。只有消费前的第二次定位一致才交接。
            local plan = job.trip.plan
            phase(context, state, plan.legs[1].kind)
            return nil, plan
        end
        job.trip, report.goal = {target = goal}, goal
        phase(context, state, "planning")
    end
    local trip = job.trip
    local plan, reason = maintenance.plan_trip(state.maintenance, context, trip, trip.target, request.no_teleport)
    if reason == "pending" then return end
    if not plan then return reason end
    local next_leg = plan.legs[1]
    if next_leg.kind ~= "portal" then
        local query, why = find.new(context, request.target)
        if not query then return why end
        job.query, trip.plan = query, plan
        phase(context, state, "confirming")
        return
    end
    job.trip = nil
    leg = new_leg(context, state, "navigate", world)
    leg.target_kind, leg.target_map_id, leg.portal = "crossing", next_leg.to, next_leg.portal
    leg.x, leg.y = next_leg.portal_at[1][1], next_leg.portal_at[1][2]
    phase(context, state, "crossing")
end

return M
