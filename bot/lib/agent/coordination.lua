-- 可选的同图分区。只改变当前 Hunt 的范围，不持有 Goal、任务或输入。
local config = require("lib.config")
local protocol = require("lib.agent.protocol")
local orders = require("lib.agent.hunt_order")
local band = require("lib.hunt.band")
local advice = require("lib.hunt.advice")
local geometry = require("lib.hunt.geometry")
local M = {}

-- 角色配置允许忽略坏行，分配快照不允许。数字只接受十进制整数。
local fields = {
    schema = 2, party_id = 1, party_generation = 1, participants = "^[0-9,]+$",
    bot_id = "^[%a]+/[%w\128-\255][%w_.\128-\255-]*$",
    session_id = "^[a-f0-9]+$", character_id = 1, request_id = "^[%w_-]+$", goal_id = "^[a-f0-9]+:g[1-9]%d*$",
    map_id = 0, scene_generation = 1, epoch = "^[a-f0-9]+$", generation = 1, revision = 1,
    phase = "^%a+$", issued_ms = 1, lease_until_ms = 1,
}
local fixed = {x_min = -2147483648, x_max = -2147483648, x_max_inclusive = "^[01]$", assist_px = 0}
local platform = {terrain_version = "^t1%-[0-9a-f]+$", platforms = "^[0-9,:%-]+$"}
local optional = {advisory = "^1$"}

local function read_assignment(root)
    local file = io.open(root .. "/coord.conf", "rb")
    if not file then return end
    local text = file:read("*a")
    file:close()
    if not text or not utf8.len(text) then return end
    if text:sub(-1) ~= "\n" then text = text .. "\n" end
    local a = {}
    for line in text:gmatch("([^\n]*)\n") do
        local key, raw = line:match("^([%a_]+)=([^%s=]+)\r?$")
        local rule = fields[key] or fixed[key] or platform[key] or optional[key]
        if not rule or a[key] ~= nil then return end
        if type(rule) == "string" then
            if not raw:match(rule) then return end
            a[key] = raw
        else
            local n = raw:match("^%-?%d+$") and math.tointeger(raw)
            if not n or n < rule then return end
            a[key] = n
        end
    end
    for key in pairs(fields) do if a[key] == nil then return end end
    if a.advisory then
        if a.phase ~= "active" then return end
        a.advisory = true
    end
    if #a.session_id ~= 32 or #a.epoch ~= 32
        or not (a.bot_id:match("^dev/") or a.bot_id:match("^live/"))
        or a.lease_until_ms <= a.issued_ms or a.lease_until_ms - a.issued_ms > 8000 then return end
    if a.schema == 3 then
        for key in pairs(fixed) do if a[key] ~= nil then return end end
        if a.phase ~= "active" or not a.terrain_version or #a.terrain_version ~= 11
            or not a.platforms or #a.platforms > 480 then return end
        return a
    end
    for key in pairs(fixed) do if a[key] == nil then return end end
    if a.schema ~= 2 or a.platforms or a.terrain_version or a.assist_px > 20 then return end
    a.x_max_inclusive = a.x_max_inclusive == "1"
    if a.phase == "active" then
        if a.x_min >= a.x_max then return end
    elseif a.phase == "hold" or a.phase == "release" then
        if a.x_min ~= 0 or a.x_max ~= 0 or a.x_max_inclusive or a.assist_px ~= 0 then return end
    else
        return
    end
    return a
end

local function valid_band(a, left, right, i, n)
    local width = right - left
    return width >= n and a.assist_px == math.min(20, width // (2 * n))
        and a.x_min == left + width * (i - 1) // n and a.x_max == left + width * i // n
        and a.x_max_inclusive == (i == n)
end

local function same_hunt(a, b)
    return a and a.request_id == b.request_id and a.goal_id == b.goal_id
        and a.map_id == b.map_id and a.scene_generation == b.scene_generation
end

local function owned(ctx, topic, session)
    local fact = ctx.shared.read(topic)
    if fact and fact.session_id == session then return fact.value end
end

-- 初次认领要求指挥和两个执行会话都已开始；普通改道时执行反馈可以落后一版。
-- 加点、补技能会主动停发心跳。保留原认领至原始时钟截止，期间不伪造新回执。
local function eligible(ctx, manager, world, s, sample, paused, handoff)
    local request, worker, c = manager.active_request, manager.maintenance, world.character
    if s.policy ~= "auto" then return "disabled" end
    if manager.condition.dead or (c and c.hp == 0) then return "safety_exit" end
    if handoff or manager.profession.refuge or worker and (worker.job or worker.handoff) then return "local_override" end
    if not request or request.kind ~= "hunt" then return "not_hunting" end
    if not world.ready or not c or not c.id or c.id <= 0 or not c.x or not c.y or not c.hp or not c.max_hp
        or c.max_hp <= 0 or not world.map_id or not world.scene_generation
        or not sample.terrain_left or not sample.terrain_right or sample.terrain_left >= sample.terrain_right then
        return "observation_stale"
    end
    if c.hp <= request.hp_floor * c.max_hp then return "safety_exit" end
    if request.character_id ~= c.id or sample.character_id ~= c.id or request.map_id ~= world.map_id
        or request.scene_generation ~= world.scene_generation then return "identity_changed" end
    local live = s.live
    if live and not band.position(live, sample) then return "identity_changed" end
    local sessions = {}
    for _, role in ipairs({"scheduler", "movement", "combat"}) do
        local entry = manager.sessions["agent:" .. role]
        if not entry or not entry.session_id or entry.stopping then return "local_override" end
        if live and s.sessions[role] ~= entry.session_id then return "identity_changed" end
        local status = ctx.tick.session_status(entry.session_id)
        if not status or status.status ~= "running" then return "not_running" end
        sessions[role] = entry.session_id
    end
    s.sessions = sessions
    if live and (live.request_id ~= request.request_id or live.character_id ~= c.id or live.map_id ~= world.map_id
        or live.scene_generation ~= world.scene_generation) then return "identity_changed" end
    if live and (live.terrain_left ~= sample.terrain_left or live.terrain_right ~= sample.terrain_right
        or live.platforms and live.terrain_version ~= sample.terrain_version) then
        return "bounds_conflict"
    end
    if paused and not live then return "paused" end
    local goal = owned(ctx, "agent.goal.status", sessions.scheduler)
    if goal and goal.request_id == request.request_id and goal.state == "active" then sample.goal_id = goal.goal_id end
    if sample.party_status ~= "joined" then return sample.party_status == "none" and "not_joined" or "party_unknown" end
    if live and goal and live.goal_id ~= sample.goal_id then return "identity_changed" end
    -- 沿途反馈只有 150ms，慢帧时下一次主控回调可能先于执行体刷新。
    -- 会话仍在运行且身份未变时只沿用旧租约，缺样不能确认、激活或续租。
    local function missing()
        if not live then return "not_running" end
        sample.goal_id = live.goal_id
    end
    if paused then return missing() end
    local order = owned(ctx, orders.TOPIC, sessions.scheduler)
    if not sample.goal_id or not order then return missing() end
    if order.goal_id ~= sample.goal_id or order.request_id ~= request.request_id
        or order.map_id ~= world.map_id or order.scene_generation ~= world.scene_generation then return "identity_changed" end
    if not live and (order.phase == "paused" or order.scope_seq) then return "paused" end
    local feedback = {}
    for _, role in ipairs({"movement", "combat"}) do
        local task = owned(ctx, protocol.task_topic(role), sessions.scheduler)
        local state = owned(ctx, protocol.state_topic(role), sessions[role])
        if not task or not state then return missing() end
        if not same_hunt(task, order) or not task.hunt or not task.task_id or task.task_id ~= order[role .. "_id"]
            or not same_hunt(state, order) or state.task_id ~= task.task_id then return "identity_changed" end
        if state.phase == "stopped" then return "not_running" end
        if not state.hunt_version or state.hunt_version < 1 then return missing() end
        feedback[role] = state
    end
    return nil, order, feedback
end

local function publish(ctx, s, a, phase)
    -- 共享事实不能比租约先消失。使用者仍独立检查两个截止，不以 TTL 延长租期。
    return ctx.shared.publish(band.TOPIC, {
        character_id = a.character_id, party_id = a.party_id, party_generation = a.party_generation,
        participants = a.participants,
        request_id = a.request_id, goal_id = a.goal_id, map_id = a.map_id, scene_generation = a.scene_generation,
        phase = phase, scope_seq = s.scope_seq, generation = a.generation, revision = a.revision,
        advisory = phase == "active" and a.advisory or nil,
        x_min = a.x_min, x_max = a.x_max, x_max_inclusive = a.x_max_inclusive, assist_px = a.assist_px,
        terrain_version = a.terrain_version, platforms = a.platforms,
        terrain_left = a.terrain_left, terrain_right = a.terrain_right,
        deadline = a.deadline, lease_until_ms = a.lease_until_ms,
    }, 9000, "scene")
end

local function applied(a, result, reason, version)
    return {
        session_id = a.session_id, character_id = a.character_id, request_id = a.request_id,
        party_id = a.party_id, party_generation = a.party_generation, participants = a.participants,
        goal_id = a.goal_id, map_id = a.map_id, scene_generation = a.scene_generation,
        epoch = a.epoch, generation = a.generation, revision = a.revision, phase = a.phase, result = result,
        advisory = a.advisory,
        lease_until_ms = a.lease_until_ms, x_min = a.x_min, x_max = a.x_max, x_max_inclusive = a.x_max_inclusive,
        assist_px = a.assist_px, hunt_version = version, reason = reason,
        terrain_version = a.terrain_version, platforms = a.platforms,
    }
end

local function close(ctx, s, result, reason, release)
    local a = release or s.live
    s.scope_seq = s.scope_seq + 1
    if not publish(ctx, s, a, "release") then
        s.pending_release = a
        result, reason = "rejected", "publish_failed"
    end
    s.applied = applied(a, result, reason)
    s.live, s.hold_seen = nil, nil
end

local function receive(ctx, s, a, now, wall, sample)
    local index, count = band.position(a, sample)
    if not index then return end
    local old = s.live
    local same_epoch = a.epoch == s.epoch
    if s.retired[a.epoch] or same_epoch and (a.generation < s.generation or a.revision <= s.revision) then return end
    local remaining = math.min(a.lease_until_ms - a.issued_ms, a.lease_until_ms - wall)
    if remaining <= 0 or a.issued_ms > wall or wall < s.wall then return end
    a.deadline = now + remaining / 1000
    a.terrain_left, a.terrain_right = sample.terrain_left, sample.terrain_right
    if a.phase == "hold" then
        if old or same_epoch and a.generation == s.generation then return end
        if s.epoch and not same_epoch then s.retired[s.epoch] = true end
        s.epoch, s.generation = a.epoch, a.generation
    else
        if not old or not same_epoch or a.generation ~= old.generation
            or old.bot_id ~= a.bot_id or old.participants ~= a.participants then return end
        if a.phase == "release" then
            s.revision = a.revision
            return close(ctx, s, "released", "released", a)
        end
        if old.phase == "hold" then
            if not s.applied or s.applied.result ~= "hold" then return close(ctx, s, "rejected", "hold_unconfirmed") end
            if a.platforms then
                if a.terrain_version ~= sample.terrain_version then
                    return close(ctx, s, "rejected", "bounds_conflict", a)
                end
                -- 拒绝非法平台串时只回显已确认的认领，避免把坏串写回状态快照。
                if not band.bind(a, ctx.scene.terrain.navigation) then return close(ctx, s, "rejected", "bounds_conflict") end
            elseif not valid_band(a, a.terrain_left, a.terrain_right, index, count) then return end
        elseif old.advisory ~= a.advisory or old.x_min ~= a.x_min or old.x_max ~= a.x_max
            or old.x_max_inclusive ~= a.x_max_inclusive
            or old.assist_px ~= a.assist_px or old.platforms ~= a.platforms or old.terrain_version ~= a.terrain_version then
            return close(ctx, s, "rejected", "bounds_conflict")
        elseif a.platforms then
            a.zones, a.navigation = old.zones, old.navigation
        end
    end
    if not old or old.phase ~= a.phase then
        s.scope_seq = s.scope_seq + 1
        s.applied, s.hold_seen = nil, nil
    end
    s.live, s.revision = a, a.revision
    if not publish(ctx, s, a, a.phase) then close(ctx, s, "rejected", "publish_failed") end
end

local function confirm(ctx, s, order, feedback)
    local a = s.live
    if not order or order.scope_seq ~= s.scope_seq then return end
    if order.reason == "band_unreachable" then return close(ctx, s, "rejected", order.reason) end
    for _, role in ipairs({"movement", "combat"}) do
        local state = feedback[role]
        if state.scope_seq ~= s.scope_seq or state.coord_revision ~= a.revision or state.hunt_version ~= order.version
            or role == "movement" and state.applied_version ~= order.version then return end
        if a.phase == "hold" and (state.phase ~= "paused" or state.reason ~= "coord_hold") then return end
    end
    local result = "active"
    if not a.advisory and (order.coord_entry or a.platforms and (order.phase == "paused"
        or not band.standing(a, ctx.game.character))) then result = "positioning" end
    if a.phase == "hold" then
        if order.phase ~= "paused" or order.reason ~= "coord_hold" then return end
        -- session_status 只看已提交的原生状态。首次读到两份反馈时不能同拍确认放键。
        if s.hold_seen ~= order.version then s.hold_seen = order.version; return end
        if ctx.tick.control_release_pending ~= false then return end
        for _, role in ipairs({"movement", "combat"}) do
            local status = ctx.tick.session_status(s.sessions[role])
            if not status or status.control_released ~= true then return end
        end
        result = "hold"
    end
    if not s.applied or s.applied.revision ~= a.revision or s.applied.result ~= result then
        s.applied = applied(a, result, nil, order.version)
    end
end

function M.step(ctx, manager, world, now, paused, handoff)
    local root = ctx.state.bot_root
    if not manager.coord then
        manager.coord = {retired = {}, scope_seq = 0, wall = 0}
    end
    local s, previous = manager.coord, ctx.state.coordination
    s.policy = config.enabled(root, "coordination") and "auto" or "off"
    local scene, terrain = ctx.game.scene, ctx.scene and ctx.scene.terrain
    local nav = terrain and terrain.navigation
    local request = manager.active_request
    local sample = band.party(ctx.game.character)
    sample.schema, sample.policy, sample.sample_seq = 2, s.policy, previous and previous.sample_seq or 0
    sample.advisory_version = 1
    sample.request_id = request and request.kind == "hunt" and request.request_id or nil
    sample.terrain_left = nav and nav.terrain_left and math.floor(nav.terrain_left)
    sample.terrain_right = nav and nav.terrain_right and math.ceil(nav.terrain_right)
    if terrain and terrain.status == "available" and nav then
        sample.terrain_version = geometry.version(nav)
        if sample.terrain_version then sample.platform_version = 1 end
    end
    local reason, order, feedback = eligible(ctx, manager, world, s, sample, paused, handoff)
    local wall = (os.time() + 1) * 1000
    local live = s.live
    if s.pending_release and (now >= s.pending_release.deadline or publish(ctx, s, s.pending_release, "release")) then
        s.pending_release = nil
    end
    if live and (now >= live.deadline or wall >= live.lease_until_ms) then
        close(ctx, s, "expired", "lease_expired")
    elseif live and reason then
        close(ctx, s, "rejected", reason == "not_hunting" and "local_override" or reason)
    elseif not reason and not s.pending_release then
        if now >= (s.next_read or 0) then
            s.next_read = now + 0.5
            local a = read_assignment(root)
            if a and (feedback or a.phase == "release")
                and a.session_id == ctx.tick.script_id
                and a.request_id == sample.request_id and a.goal_id == sample.goal_id
                and a.map_id == world.map_id and a.scene_generation == world.scene_generation then
                receive(ctx, s, a, now, wall, sample)
            end
        end
        if s.live then confirm(ctx, s, order, feedback) end
    end
    advice.update(ctx, s, sample, world, now, wall, not reason and feedback and not s.live and not s.pending_release)
    s.wall = math.max(s.wall, wall)
    sample.eligible, sample.reason = not reason, reason
    local worker = manager.maintenance
    local busy = paused or handoff or manager.profession.refuge or worker and (worker.job or worker.handoff)
    ctx.state.support_activity = busy and "busy" or not request and "idle" or not reason and "hunt" or "busy"
    -- 只转交这一拍已核对会话、任务和指令版本的反馈。缺反馈时保留租约不等于仍在投入。
    local current = not paused and not busy and not reason and order and feedback
        and order.scope_seq == (s.live and s.scope_seq) and feedback.combat.scope_seq == order.scope_seq
        and feedback.combat.hunt_version == order.version and feedback.movement.hunt_version == order.version
        and feedback.combat.phase ~= "blocked" and feedback.combat.phase ~= "waiting_observation"
        and feedback.combat.phase ~= "paused" and feedback.movement.phase ~= "blocked" and not order.coord_entry
        and (order.phase == "travel" or order.phase == "fight" and feedback.combat.phase ~= "area_empty")
    ctx.state.field_order = current and order or nil
    -- 仅借本端同版本反馈核对收招中的投入；不能用反馈续期，也不转发对象号。
    ctx.state.field_attack = current and feedback.combat.mixed_targets and feedback.combat or nil
    sample.applied = s.applied
    if scene and type(scene.players) == "table" then
        local ids = {}
        sample.players_complete = scene.players_complete
        for _, player in ipairs(scene.players) do
            if player.character_id then ids[#ids + 1] = player.character_id else sample.players_complete = false end
        end
        sample.visible_ids = ids
    end
    if not previous or previous.eligible ~= sample.eligible or previous.reason ~= sample.reason
        or previous.party_id ~= sample.party_id or previous.party_generation ~= sample.party_generation
        or previous.party_status ~= sample.party_status
        or previous.character_id ~= sample.character_id or previous.request_id ~= sample.request_id
        or previous.goal_id ~= sample.goal_id or previous.applied ~= sample.applied
        or s.map_id ~= world.map_id or s.scene_generation ~= world.scene_generation then
        ctx.state.force_publish = true
    end
    s.map_id, s.scene_generation = world.map_id, world.scene_generation
    ctx.state.field_graph = manager.targets_map == world.map_id and manager.targets_generation == world.scene_generation
        and manager.observed_graph or nil
    ctx.state.coordination = sample
end

return M
