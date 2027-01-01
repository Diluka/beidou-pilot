-- combat 执行体（#816 唯一契约）：只写 skill 槽，在一场战斗会话内按 directive
-- 选择目标并执行技能/普攻；站位和战斗起跳均由移动执行，不用物品、不拾取。
--
-- Goal 只表示战斗会话；攻击区域/模式/目标由 directive（内联静态参数或共享事实）
-- 提供，更新 directive 不重建 Goal、不释放 skill 槽。观察/几何判定通过 env 注入，
-- 便于离线测试；入口用 lib.world + lib.hunt_range 实现。
local protocol = require("lib.agent.protocol")
local config = require("lib.config")
local hunt_order = require("lib.agent.hunt_order")
local band = require("lib.hunt.band")
local trends = require("lib.hunt.trends")
local priority = require("lib.hunt.priority")
local recent = require("lib.combat.recent")
local range = require("lib.hunt_range")
local audit = require("lib.combat.audit")
local directive_module = require("lib.combat.directive")
local displacement = require("lib.movement.displacement")
local mob_filter = require("lib.combat.mob_filter")
local dead_zone = require("lib.combat.dead_zone")
local positioning = require("lib.combat.positioning")
local motion = require("lib.combat.motion")
local focus = require("lib.combat.focus")
local hunt_effects = require("lib.combat.hunt_effects")
local skills = require("lib.combat.skills")
local space = require("lib.combat.space")
local tactics = require("lib.combat.tactics")
local terrain = require("lib.terrain")

local M = {}

local STATE_INTERVAL = 0.15
local STALL_SECONDS = 15
local ATTACK_EVENT_INTERVAL = 1
local TASK_LOST_SECONDS = 2
local HP_FLOOR_DEFAULT = 0
local PROXIMITY_VERTICAL = 60
-- 不在一次原生动作结束后原地连打；前进一段再争取下一次出手机会。
local ESCORT_STRIDE = 48

local function scalar(value)
    local kind = type(value)
    return kind == "boolean" or kind == "number" or kind == "string"
end

local function flat(value)
    if type(value) ~= "table" then return false end
    for key, item in pairs(value) do
        if type(key) ~= "string" or not scalar(item) then return false end
    end
    return true
end

local function event(env, topic, value, options)
    if type(env.event) ~= "function" or not flat(value) then return end
    env.event(topic, value, options or {level = "normal", ttl_ms = protocol.RESULT_TTL_MS})
end

local function publish(env, topic, value, ttl_ms)
    if type(env.publish) ~= "function" or not flat(value) then return end
    return env.publish(topic, value, ttl_ms or protocol.STATE_TTL_MS)
end

local function release_skill(env)
    local api = env.player
    if api and type(api.skill) == "function" then api.skill(nil) end
end

local function state_value(state, phase, reason)
    local value = {
        task_id = state.task_id,
        executor = "combat",
        phase = phase or state.phase or "idle",
        request_id = state.params.request_id,
        goal_id = state.goal_id,
        skill_id = state.skill_id or 0,
        x = state.stance and state.stance.x,
        y = state.stance and state.stance.y,
        mode = state.directive and state.directive.mode or "",
        target_id = state.target_id or 0,
        attacks = state.attacks or 0,
        hits = state.hits or 0,
        misses = state.dead_zone and state.dead_zone.pending_misses or 0,
        dead_zone_samples = state.dead_zone and #(state.dead_zone.samples[state.skill_id or 0] or {}) or 0,
    }
    if state.params.hunt then
        value.map_id, value.scene_generation = state.params.map_id, state.params.scene_generation
        value.hunt_version = state.hunt_order_version or 0
        if state.lease then
            value.scope_seq, value.coord_revision = state.lease.scope_seq, state.lease.revision
        end
        value.can_engage, value.count = state.can_engage == true, state.hunt_count
        value.tactic = state.tactic
        local recovery = state.effect_recovery
        if recovery and recovery.targets and (phase == "engaged" or reason == "posture_busy") then
            value.mixed_at, value.mixed_targets = recovery.at, recovery.targets
        end
        if phase == "engaged" then
            value.aim_since = state.aim_since
            value.direction = state.attack_direction
            value.hold_position = state.hold_position or state.tactic == "motion_clear" or nil
            value.route_target_id = state.route_target_id
        end
        local jump = state.jump
        if jump and phase == "jump_throw" then
            value.jump_id, value.jump_x, value.jump_y = jump.id, jump.x, jump.y
            value.jump_hp, value.jump_direction, value.jump_far_x = jump.hp, jump.direction, jump.far_x
            value.jump_run, value.skill_id = jump.run, jump.shot.skill_id or 0
        end
    end
    if reason ~= nil then value.reason = tostring(reason) end
    return value
end

local function publish_state(state, env, phase, reason)
    if state.assignment and phase == "positioning" and not band.inside(state.assignment, state.stance.x, state.stance.y) then
        audit.check(state.audit, "stance", false)
        state.target_id = nil
        phase, reason = "waiting_position", "outside_band"
    end
    local changed = state.phase ~= phase or state.reason ~= reason or state.last_can_engage ~= state.can_engage
        or state.last_target_id ~= state.target_id or state.last_hits ~= state.hits or state.last_tactic ~= state.tactic
    -- 低频采样的两个端点之间可能换怪再切回；只有连续瞄准才给打空附意图参考。
    if state.params.hunt and (phase ~= "engaged" or state.phase ~= phase or state.last_target_id ~= state.target_id
        or state.last_aim_skill ~= state.skill_id) then
        state.aim_since = phase == "engaged" and env.real_now or nil
        state.last_aim_skill = state.skill_id
    end
    state.last_tactic = state.tactic
    state.last_can_engage, state.last_target_id, state.last_hits = state.can_engage, state.target_id, state.hits
    state.phase, state.reason = phase, reason
    if phase ~= "positioning" then state.stance = nil end
    if phase ~= "jump_throw" then state.jump = nil end
    if not state.task_id then return end
    if not state.jump and not changed and state.last_state_at
        and env.now - state.last_state_at < STATE_INTERVAL then return end
    state.last_state_at = env.now
    local value = state_value(state, phase, reason)
    -- 普通战斗的反馈也按角色共享；不能让上一张图的对象号出现在新场景心跳中。
    if phase == "engaged" and not state.params.hunt then value.scene_generation = env.context.tick.scene_generation end
    local ok = publish(env, protocol.state_topic("combat"), value)
    if ok and state.audit and value.x then audit.sent(state, "stance", value) end
end

local function travel(state, env, reason)
    release_skill(env)
    state.target_id, state.skill_id = nil, nil
    publish_state(state, env, "travelling", reason)
    return true
end

function M.reset_encounter(state)
    if state.priorities then
        trends.reset(state)
        state.priorities = nil
    end
end

local function finish(state, env, status, reason)
    local task_id = state.task_id
    release_skill(env)
    M.reset_encounter(state)
    state.recent = nil
    audit.flush(state, env, true)
    state.lease, state.assignment, state.audit, state.target_scope = nil, nil, nil, nil
    if task_id then
        local value = {
            task_id = task_id,
            executor = "combat",
            status = status,
            reason = reason or "",
            mode = state.directive and state.directive.mode or "",
            target_id = state.target_id or 0,
            attacks = state.attacks or 0,
            hits = state.hits or 0,
        }
        event(env, protocol.result_topic("combat"), value)
        env.receipt = value
        event(env, "combat.result", value)
    end
    state.finished_task_id = task_id
    state.task_id, state.goal_id, state.status = nil, nil, nil
    state.phase, state.target_id, state.locked_id = "idle", nil, nil
    state.directive, state.attacks, state.hits, state.engaged = nil, 0, 0, false
    state.pending_hits, state.last_state_at = nil, nil
    state.effect_recovery, state.try_original, state.held_mixed = nil, nil, nil
    state.task_missing_since, state.selection_epoch = nil, nil
end

local function accept_task(state, fact, env)
    state.ray_wait = nil
    state.focus = nil
    if state.finished_task_id and state.finished_task_id ~= fact.task_id then
        state.finished_task_id = nil
    end
    if state.task_id and state.task_id ~= fact.task_id then
        finish(state, env, "cancelled", "superseded")
    end
    state.task_id = fact.task_id
    state.goal_id = fact.goal_id
    state.stance, state.reason, state.skill_id = nil, nil, nil
    state.progress_at, state.progress_x, state.progress_y = env.now, nil, nil
    state.attack_event_at, state.last_mp, state.last_shot_x = nil, nil, nil
    state.hunt_order_version, state.hunt_blocked, state.hunt_count = nil, nil, nil
    state.can_engage, state.last_can_engage = nil, nil
    state.types, state.type_error = mob_filter.parse(fact.mob_ids)
    state.jump, state.jump_attempt, state.tactic = nil, nil, nil
    state.params = {}
    for key, value in pairs(fact) do
        if key ~= "task_id" and key ~= "executor" and key ~= "slots" and key ~= "version" and key ~= "goal_id" then
            state.params[key] = value
        end
    end
    state.hp_floor = tonumber(fact.hp_floor) or HP_FLOOR_DEFAULT
    state.phase, state.attacks, state.hits, state.engaged = "starting", 0, 0, false
    state.target_id, state.locked_id, state.selection_epoch = nil, nil, nil
    state.directive, state.pending_hits = nil, {}
    state.task_missing_since, state.last_state_at = nil, nil
    state.dead_zone = state.dead_zone or dead_zone.new()
    -- directive 更新不产生 accept；只有新 Goal/Task 才进入这里。
    event(env, "combat.accept", {task_id = state.task_id, goal_id = tostring(state.goal_id or "")})
    return true
end

local function read_task(env)
    local fact = env.read(protocol.task_topic("combat"))
    if type(fact) ~= "table" or type(fact.value) ~= "table" then return nil end
    local value = fact.value
    if value.executor ~= "combat" or type(value.task_id) ~= "string" then return nil end
    local request = protocol.current_task(env, value, fact.session_id)
    if not request then return nil end
    if value.controller and value.mode == "objects" then value.object_ids = request.object_ids end
    return value
end

local function read_control(env)
    local fact = env.read(protocol.control_topic("combat"))
    if type(fact) ~= "table" or type(fact.value) ~= "table" then return nil end
    return fact.value
end

local function distance_squared(left, right)
    local dx, dy = left.x - right.x, left.y - right.y
    return dx * dx + dy * dy
end

local function find_mob(world, object_id)
    for _, mob in ipairs(world.mobs or {}) do
        if tonumber(mob.object_id) == object_id then return mob end
    end
    return nil
end

local function choose_target(list, character, focus_id)
    if #list == 0 then return nil end
    for _, mob in ipairs(list) do
        if tonumber(mob.object_id) == focus_id then return mob end
    end
    local best, best_distance
    for _, mob in ipairs(list) do
        local distance = distance_squared(mob, character)
        if not best or distance < best_distance
            or (distance == best_distance and tonumber(mob.object_id) < tonumber(best.object_id)) then
            best, best_distance = mob, distance
        end
    end
    return best
end

local function select_target(state, world, directive, list)
    if #list == 0 then return nil end
    local focus = directive.focus_object_id
    if directive.mode == "area_single" then
        if state.selection_epoch ~= directive.selection_epoch then
            state.selection_epoch = directive.selection_epoch
            state.locked_id = nil
        end
        if state.locked_id then
            for _, mob in ipairs(list) do
                if tonumber(mob.object_id) == state.locked_id then return mob end
            end
            -- 锁定对象离开选区后结束本轮，不偷偷换成另一只怪。
            return nil
        end
        local mob = choose_target(list, world.character, focus)
        state.locked_id = mob and tonumber(mob.object_id) or nil
        return mob
    end
    return choose_target(list, world.character, focus)
end

-- 观察窗口内只对同一实例有前后两次血量的下降计数。离开可见列表不是击杀凭据。
local function observe_hit(state, world, env, id, pending)
    if env.now <= pending.since then return end
    local mob = find_mob(world, id)
    if not mob or mob.active == false then
        if mob or world.monsters_complete then
            state.pending_hits[id] = nil
            state.progress_at = env.now
        elseif env.now - pending.since >= 1 then
            state.pending_hits[id] = nil
        end
        return
    end
    local hp = mob.hp_percent
    if pending.sequence then
        local tick = env.context.tick
        if tick.index ~= pending.index + 1 or tick.time - pending.time >= protocol.STATE_TTL_MS / 1000
            or mob.template_id ~= pending.template_id or mob.hp_source ~= "server_mob_hp"
            or not hp or not mob.hp_sequence or mob.hp_sequence < pending.sequence
            or mob.hp_sequence > pending.sequence + 1 or mob.hp_sequence == pending.sequence and hp ~= pending.hp then
            state.pending_hits[id] = nil
            return
        end
        pending.index, pending.time = tick.index, tick.time
    end
    if hp and pending.hp and hp < pending.hp then
        state.pending_hits[id] = nil
        if not state.params.escort then dead_zone.record_hit(state.dead_zone) end
        state.progress_at = env.now
        state.hits = state.hits + 1
        event(env, "combat.hit", {task_id = state.task_id, target_id = id, killed = hp <= 0 and 1 or 0,
            intent_skill_id = pending.skill_id, attribution = "unknown", before = pending.hp, after = hp})
        return
    end
    -- 原版弹道及 HP 回包需要时间，不能把施法后的下一帧当成未命中。
    if (state.params.positioning or state.params.escort) and env.now - pending.since < 1 then return end
    state.pending_hits[id] = nil
    if pending.sequence and id == state.target_id and hp and hp >= pending.hp then
        -- 一个完整观察窗没有看到目标掉血。不判定未命中，只给已核验的原攻击一次机会。
        state.try_original = id
    end
    if state.params.escort then return end  -- 赶路中不把移动目标的血量用于学习站位死区。
    if id ~= state.target_id or not hp or not pending.hp or pending.ambiguous then return end
    local skill_id = pending.skill_id or 0
    local caster = pending.caster
    local target = pending.region
    if caster and target and dead_zone.record_miss(state.dead_zone, skill_id, caster, target) then
        event(env, "combat.dead_zone", {
            task_id = state.task_id,
            skill_id = skill_id,
            map_id = world.map_id or 0,
        })
    end
end

local function attack_region(shot, character, target, direction)
    local reach = 60
    local effect = shot.effects and shot.effects[1]
    local geometry = effect and effect.geometry
    if geometry and type(geometry.far_x) == "number" and geometry.far_x > 0 then reach = geometry.far_x end
    local sign = direction == "left" and -1 or 1
    local caster = {left = character.x, right = character.x + sign * reach}
    local rect = target.attack_rect
    local target_region
    if type(rect) == "table" and type(rect.left) == "number" and type(rect.right) == "number" then
        target_region = {left = rect.left, right = rect.right}
    else
        target_region = {left = target.x - 20, right = target.x + 20}
    end
    return caster, target_region
end

local function swing(state, env, shot, direction, world, target)
    if shot.projection_only then
        release_skill(env)
        publish_state(state, env, "waiting_observation", "effect_unconfirmed")
        return nil
    end
    local api = env.player
    if not api then return false, "player_unavailable" end
    local a, scope, kind = state.assignment, state.target_scope, state.target_scope
    if a then
        if state.params.escort then kind, scope = "escort", "primary"
        elseif state.tactic == "clear_path" then kind, scope = "clear", "primary" end
        if not audit.check(state.audit, kind, band.standing(a, world.character) and band.target(a, target, scope)) then
            release_skill(env)
            state.target_id, state.skill_id = nil, nil
            publish_state(state, env, "waiting_position", "outside_band")
            return nil
        end
    end
    if shot.action == "skill" then
        local ok, reason = api.skill(shot.skill_id)
        if ok == false then return false, reason or "skill_rejected" end
    else
        local ok, reason = api.attack()
        if ok == false then return false, reason or "attack_rejected" end
    end
    if not state.engaged then state.progress_at = env.now end
    state.engaged = true
    state.attack_direction = direction
    state.target_id = target.object_id
    state.skill_id = shot.skill_id
    -- 同一技能连续写入不产生新的按下边沿。放键或换技能后才重新取时间和候选。
    local prior = state.held_mixed
    local index = shot.coverage and env.context.tick.index
    local held = index and prior and prior.index == index - 1 and prior.id == shot.skill_id
    state.effect_recovery = shot.coverage and (held and prior or {at = env.real_now, id = shot.skill_id})
    state.held_mixed = state.effect_recovery
    if state.held_mixed then state.held_mixed.index = index end
    if not held and shot.coverage and shot.coverage > 1 and env.real_now then
        -- 本端反馈只保留不超过选怪预算的候选，供主控在收招时复核；不是命中名单。
        local targets = {}
        for _, row in ipairs(shot.targets) do
            local mob = find_mob(world, row.object_id)
            if mob and mob.template_id then
                targets[#targets + 1] = ("%d:%d"):format(row.object_id, mob.template_id)
                if #targets == shot.coverage then break end
            end
        end
        if #targets > 1 then state.effect_recovery.targets = table.concat(targets, ",") end
    end
    state.try_original = nil
    if state.params.escort and not state.hold_position then state.last_shot_x = world.character.x end
    -- 每拍写的是当前意图。续按同一技能不重置观察起点，也不把每个 tick 计为一次新请求。
    local pending = state.pending_hits[state.target_id]
    local ambiguous = state.hold_position or shot.may_redirect or shot.interchangeable ~= nil or shot.intervening ~= nil
    if shot.targets then
        -- 选取顺序未知，逐对象观察可能覆盖的集合，不把提交、扣蓝或消失当作伤害。
        local tick = env.context.tick
        for _, row in ipairs(shot.targets) do
            local id = row.object_id
            local prior = state.pending_hits[id]
            if not prior or prior.skill_id ~= shot.skill_id then
                local mob = find_mob(world, id)
                local hit = {skill_id = shot.skill_id, since = env.now, ambiguous = true}
                if mob and mob.hp_source == "server_mob_hp" and mob.hp_sequence and mob.hp_percent then
                    hit.sequence, hit.template_id, hit.hp = mob.hp_sequence, mob.template_id, mob.hp_percent
                    hit.index, hit.time = tick.index, tick.time
                end
                state.pending_hits[id] = hit
            end
        end
    end
    if pending and not state.jump and state.phase == "engaged" and pending.skill_id == shot.skill_id then
        pending.ambiguous = pending.ambiguous or ambiguous
        return true
    end
    state.attacks = (state.attacks or 0) + 1
    if not shot.targets then
        local caster, target_region = attack_region(shot, world.character, target, direction)
        state.pending_hits[state.target_id] = {
            skill_id = shot.skill_id,
            hp = type(target.hp_percent) == "number" and target.hp_percent or nil,
            since = env.now,
            ambiguous = ambiguous,
            caster = caster,
            region = target_region,
        }
    end
    local first = a and audit.sent(state, kind, world.character, target) == 1
    if first or state.jump or shot.coverage or not state.attack_event_at or env.now - state.attack_event_at >= ATTACK_EVENT_INTERVAL then
        state.attack_event_at = env.now
        local attack = {
            task_id = state.task_id,
            target_id = state.target_id or 0,
            template_id = target.template_id,
            action = shot.action,
            skill_id = shot.skill_id or 0,
            direction = direction,
            tactic = state.tactic,
            coverage = shot.coverage, basis = shot.basis,
            present = shot.present, reserved = shot.reserved, damage_limit = shot.damage_limit,
            mp_before = shot.coverage and world.character.mp,
        }
        if target.can_fly == true then
            attack.can_fly, attack.target_x, attack.target_y = true, target.x, target.y
        end
        if a then
            attack.x, attack.target_x, attack.target_scope = world.character.x, target.x, scope
            attack.hunt_version, attack.scope_seq = state.hunt_order_version, a.scope_seq
            attack.generation, attack.coord_revision = a.generation, a.revision
            attack.x_min, attack.x_max = a.x_min, a.x_max
            attack.x_max_inclusive, attack.assist_px = a.x_max_inclusive, a.assist_px
            if a.platforms then
                attack.terrain_version, attack.y, attack.target_y = a.terrain_version, world.character.y, target.y
                attack.platform = terrain.platform_at(a.navigation, attack.x, attack.y, 12)
                attack.target_platform = terrain.platform_at(a.navigation, target.x, target.y, 12)
            end
        end
        event(env, "combat.attack", attack)
    end
    return true
end

local function blocked(state, env, reason)
    state.hunt_blocked = {reason = reason, target_id = state.target_id}
    release_skill(env)
    publish_state(state, env, "blocked", reason)
    return true
end

local function resume_jump(state, world, env, move)
    local jump = state.jump
    local target = find_mob(world, jump.target_id)
    if target and state.types and not state.types[target.template_id] then target = nil end
    local technique = state.technique
    local action = technique and technique.resume and technique.resume(jump, world, move, target, env)
    if action == "attack" then
        local game = env.context.game
        local attacks = game.local_attacks
        local accepted, reason = swing(state, env, jump.shot, jump.direction, world, target)
        if accepted == nil then return end
        if not accepted then return blocked(state, env, reason) end
        jump.sent = true
        if attacks and attacks.status == "ok" and attacks.last_seq and world.character.on_ground == false then
            state.air_sample = {scene = world.scene_generation, seq = attacks.last_seq, id = target.object_id,
                skill = jump.shot.skill_id or 0, source = jump.y, y = world.character.y, t = env.now}
        end
        state.pending_hits[target.object_id].ambiguous = true
        publish_state(state, env, "jump_throw", "attacking")
    elseif action == "released" then
        release_skill(env)
        publish_state(state, env, "engaged", "jump_released")
    elseif action then
        publish_state(state, env, "jump_throw", action)
    else
        release_skill(env)
        publish_state(state, env, "waiting_position", "jump_interrupted")
    end
end

-- 只在趋势桶更新时排序。两次更新之间只保留连续出现的候选，离场后重现的同号对象不继承顺位。
local function observe_encounter(state, env, world, list, navigation)
    local graph, continuing = trends.sample(state, env, world, list, navigation)
    state.sampled = true
    if continuing then return end
    local active = {}
    if graph then
        local ranking = priority.rank(graph, graph.last_sample_ms, recent.observe(state, graph))
        trends.publish(state, env, graph, ranking)
        for _, row in ipairs(ranking.targets) do
            if row.tier > 0 then active[row.object_id] = row.tier end
        end
    end
    state.priorities = active
end

-- 原打法已找到可直接出手的对象。只为更高档的同向候选多核验一次真实弹道；
-- 遮挡、未知、死区一律保留原选择，不因优先级改变走位、职业技巧或中断续按。
local function preferred_target(state, env, world, shot, list, target, facing)
    local tiers, c = state.priorities, world.character
    local best, tier = nil, tiers[target.object_id] or 0
    for _, mob in ipairs(list) do
        local value = tiers[mob.object_id]
        if value and value > tier and range.may_overlap(shot, c, mob, facing) then
            local caster, region = attack_region(shot, c, mob, facing)
            if not dead_zone.covers(state.dead_zone, shot.skill_id or 0, caster, region) then
                best, tier = mob, value
            end
        end
    end
    if best then
        local status, _, direction = env.aim(shot, c, best, facing, env.attack_terrain(), world)
        if status == "inside" and direction == facing then return best end
    end
    return target
end

-- 先保留已经能打的基准。只为最后选出的替代对象多查一次弹道，不改站位、清障或主攻范围。
local function cooperate(state, env, world, shot, list, target, direction, facing)
    local c, tiers = world.character, state.priorities or {}
    local best = {mob = target, distance = math.sqrt(distance_squared(target, c)), ready = true}
    local candidates = {best}
    for _, mob in ipairs(list) do
        if mob ~= target and (tiers[mob.object_id] or 0) >= (tiers[target.object_id] or 0)
            and positioning.may_hit(shot, c, mob) then
            candidates[#candidates + 1] = {mob = mob, distance = math.sqrt(distance_squared(mob, c)), ready = true}
        end
    end
    local choice = focus.pick(state.focus, candidates, best)
    if choice ~= best then
        local status, _, face = env.aim(shot, c, choice.mob, facing, env.attack_terrain(), world)
        if status == "inside" then
            local caster, region = attack_region(shot, c, choice.mob, face)
            if dead_zone.covers(state.dead_zone, shot.skill_id or 0, caster, region) then return target, direction end
            if face == direction or face == facing then return choice.mob, face end
            -- 转身由移动执行体轻推方向；不为协作在平台边或硬分区边增加这一步。
            local graph = env.navigation()
            local here = graph and terrain.platform_at(graph, c.x, c.y, graph.model.stand_height)
            local x = c.x + (face == "left" and -19 or 19)
            if c.action_idle and here and band.inside(state.assignment, x, c.y)
                and terrain.platform_at(graph, x, c.y, graph.model.stand_height) == here then
                return choice.mob, face
            end
        end
    end
    return target, direction
end

local function prepare_hunt(state, task, world, env)
    local previous = state.hunt_order_version
    local order, why, a, lease = env.order
    if order then
        state.hunt_order_version = order.version
    else
        order, why, a, lease = hunt_order.read(state, task, world, env)
    end
    if state.audit and (not a or state.audit.counts.scope_seq ~= a.scope_seq) then
        audit.flush(state, env, true)
        if order then state.audit = nil end
    end
    if a and a.phase == "active" and not state.audit then state.audit = audit.new(a, state.task_id) end
    if lease and (not state.lease or lease.revision ~= state.lease.revision) then state.last_state_at = nil end
    state.lease = lease
    state.assignment, state.target_scope = a, order and (order.target_scope or "primary")
    if not order or order.version ~= previous then
        release_skill(env)
        state.motion_wait_id, state.side_offset = nil, nil
        state.effect_recovery, state.try_original, state.held_mixed = nil, nil, nil
        state.directive, state.stance, state.target_id, state.skill_id = nil, nil, nil, nil
        state.jump, state.jump_attempt, state.tactic, state.contact_id = nil, nil, nil, nil
        state.pending_hits, state.engaged = {}, false
        state.progress_at, state.progress_x, state.progress_y = env.now, nil, nil
        if not order then
            publish_state(state, env, "waiting_directive", why)
            return
        end
        state.hunt_blocked, state.last_state_at = nil, nil
        -- 单纯改道不是一次新的出手机会，沿途防御继续遵守最小前进距离。
        if order.phase == "fight" then state.last_shot_x = nil end
    end
    state.params.positioning = order.phase == "fight"
    state.params.escort = order.phase == "travel" or order.phase == "scout"
    if order.phase == "paused" or order.phase == "wait" then
        release_skill(env)
        publish_state(state, env, order.phase, order.reason)
        return
    end
    if order.coord_entry or not band.standing(a, world.character) then
        state.pending_hits, state.tactic = {}, nil
        travel(state, env, order.coord_entry and "coord_entry" or "outside_band")
        return
    end
    if world.monsters_complete ~= true then
        release_skill(env)
        if a then state.target_id, state.pending_hits, state.tactic, state.hunt_blocked = nil, {}, nil, nil end
        publish_state(state, env, "waiting_observation", "monsters_incomplete")
        return
    end
    -- 移动收尾、待命中和跳镖初升都可能跨拍；不能继续沿用已经越界的目标或站位。
    if a and state.target_id then
        local target = find_mob(world, state.target_id)
        local scope = (state.params.escort or state.tactic == "clear_path") and "primary" or state.target_scope
        if not target or target.active == false or (target.hp_percent and target.hp_percent <= 0)
            or not band.target(a, target, scope)
            or state.jump and (not target.y or target.x < order.region_left or target.x > order.region_right
                or target.y < order.region_top or target.y > order.region_bottom) then
            release_skill(env)
            -- 只撤输入和站位；旧实例离场仍需由 observe_hit 更新进展时钟。
            state.target_id, state.skill_id, state.jump, state.stance = nil, nil, nil, nil
            state.hunt_blocked, state.tactic, state.last_state_at = nil, nil, nil
        end
    end
    local move = env.move or directive_module.movement(task, world, env, order)
    if state.params.positioning then
        if state.hunt_blocked then
            state.target_id = state.hunt_blocked.target_id
            release_skill(env)
            publish_state(state, env, "blocked", state.hunt_blocked.reason)
            return
        end
        if move and move.phase == "blocked" then
            if not a then state.target_id = move.target_id or state.target_id end
            blocked(state, env, move.reason or "attack_stance_unavailable")
            return
        end
    end
    local c = world.character
    local technique = tactics(state, c.job)
    local native = env.character
    for _, status in ipairs(native and native.buffs or {}) do
        if status.stat == "STUN" or status.stat == "SEAL" or status.stat == "MONSTER_RIDING" then
            release_skill(env)
            state.jump = nil
            publish_state(state, env, "waiting_observation", "restricted")
            return
        end
    end
    if state.jump then
        resume_jump(state, world, env, move)
        return
    end
    local loadout, reason = skills.loadout(c, world.inventory_info, task)
    if not loadout then
        loadout, reason = hunt_effects.fallback(state, world, task, native, hunt_effects.path(env), reason)
    end
    if not loadout and not task.skill_id and not task.area_skill_id then
        loadout = require("lib.combat.opportunity").close_loadout(env.context, state, reason)
    end
    if not loadout then
        release_skill(env)
        state.target_id, state.skill_id, state.pending_hits = nil, nil, {}
        publish_state(state, env, "paused", reason)
        return
    end
    local shot = loadout.single or loadout.area
    if shot.weapon_id then state.verified_weapon = shot.weapon_id end
    -- 自由狩猎允许原版替选；分区时只许可本次范围内的候选，保留完整场景判断干扰。
    if not a and order.mode ~= "objects" and shot.effects[1].geometry.melee_guard then shot.free_aim = true end
    -- 场景恢复可以重新计时；仅一只怪的弹道一直查不到不能让它永久占住战场。
    if state.phase == "paused" or state.phase == "waiting_observation" and state.reason ~= "terrain_clearance_unknown" then
        state.progress_at = env.now
    end
    -- 助跑、按门时角色仍可能接地。保留已委派的站位，不抢先出手或判空。
    if not c.on_ground or c.on_rope or (move and (move.can_redirect == false or move.reason == "finishing_edge")) then
        if state.params.escort then
            travel(state, env, "movement_priority")
            return
        end
        release_skill(env)
        publish_state(state, env, state.stance and "positioning" or "waiting_position", "movement_priority")
        return
    end
    local graph = env.navigation()
    if not graph then
        release_skill(env)
        publish_state(state, env, "waiting_observation", "navigation_unavailable")
        return
    end
    if order.phase == "fight" and shot.effects[1].geometry.melee_guard then
        shot.pressure = motion.pressure(world, shot)
    end
    if order.turret and order.phase == "fight" then
        state.hunt_count = order.count
        local target, direction
        if not a and shot.skill_id == order.turret and shot.weapon_id == order.weapon
            and terrain.platform_at(graph, c.x, c.y, graph.model.stand_height) == order.platform then
            target, direction = directive_module.turret(order, world, shot, env.facing(), env.attack_terrain(),
                state.types, state.turret_offset or 0)
            state.turret_offset = target and 0 or (state.turret_offset or 0) + 1
        end
        if target then return {mode = order.mode, turret_dir = direction}, {target}, shot end
        release_skill(env)
        state.target_id, state.skill_id, state.tactic = nil, nil, "turret"
        publish_state(state, env, "area_empty", direction or "turret_changed")
        return
    end
    -- 机动狩猎保留贴身解围；定向狩猎仍只为主攻或当前路段上的阻挡出手。
    local contact, contact_dir
    if not order.turret and technique and technique.contact and (state.params.positioning or task.avoid_damage ~= false) then
        contact, contact_dir = technique.contact(graph, world, shot, env.facing())
    end
    local previous_contact = state.contact_id
    state.contact_id = nil
    if order.phase ~= "scout" then
        if a then mob_filter.projectiles(shot, graph, state.types, nil, a) end
        local function candidates_for(attack)
            if order.mode == "objects" then return directive_module.candidates(world, order, attack) end
            return directive_module.hunt_candidates(order, world, graph, attack, env, state.types, a, state.audit, technique)
        end
        local list, direct_only, flight_point = candidates_for(shot)
        local area, facing = loadout.area, env.facing()
        local focus
        if area and facing and order.phase == "fight" then
            local candidates, direct, point = list, direct_only, flight_point
            if area ~= shot then
                candidates, direct, point = candidates_for(area)
            end
            local best, count, dir = space.coverage(area, candidates, c, facing,
                state.types and world.mobs, a, order.target_scope)
            if count >= 2 or not loadout.single or #list == 0 then
                list, direct_only, flight_point, shot = candidates, direct, point, area
                if best then focus = best.object_id end
                if count >= 2 then shot.area_direction = dir end
            end
        end
        state.hunt_count = #list
        if order.phase == "fight" then
            if env.context then observe_encounter(state, env, world, list, graph) end
            -- 机动和硬分区同样先看另一侧。只在原许可名单里转向，不扩大沿路清障范围。
            if shot.pressure and not order.focus_object_id and not direct_only then
                local side = shot.pressure.left and "right" or "left"
                if not shot.pressure[side] and (contact or facing ~= side) then
                    local other
                    other, state.side_offset = directive_module.open_side(world, shot, list, side,
                        env.attack_terrain(), state.side_offset)
                    if other then return {mode = order.mode, safe_dir = side}, {other}, shot end
                end
            end
            if contact and band.target(a, contact, order.target_scope)
                and (order.mode ~= "objects" or contact == find_mob({mobs = list}, contact.object_id)) then
                local primary = not state.types or state.types[contact.template_id]
                local obstacle = false
                if not primary and task.avoid_damage ~= false and #list > 0 and order.target_scope ~= "edge" then
                    local route = directive_module.escort_directive(task, world, env, move)
                    obstacle = previous_contact == contact.object_id or route and contact_dir == route.direction
                        and (contact.x - c.x) * (contact.x - route.walk_to) <= 0
                    if not obstacle and not route and not direct_only then
                        local main = choose_target(list, c, order.focus_object_id)
                        obstacle = terrain.platform_at(graph, main.x, main.y, 12) == order.platform
                            and terrain.platform_at(graph, c.x, c.y, 12) == order.platform
                            and (contact.x - c.x) * (contact.x - main.x) <= 0 and not main.can_fly
                    end
                end
                if primary or obstacle then
                    state.contact_id = contact.object_id
                    return {mode = order.mode, contact_dir = contact_dir, clear = not primary}, {contact}, shot
                end
            end
            -- 被推开后先接射同一只，再恢复普通扫图；不把这次近战变成额外追击。
            if previous_contact and not contact and not order.focus_object_id then
                for _, mob in ipairs(list) do
                    if mob.object_id == previous_contact and positioning.may_hit(shot, c, mob) then
                        focus = previous_contact
                        break
                    end
                end
            end
            if #list == 0 and order.mode ~= "objects" and not order.skip_ids and not shot.projection_only then
                local next_mob = directive_module.continue_here(order, world, graph, shot, env, state.types, a, state.audit)
                if next_mob then
                    return {mode = order.mode, direct_only = true, continuation = true}, {next_mob}, shot
                end
            end
            return {mode = order.mode, focus_object_id = focus or order.focus_object_id,
                area = area, platform = order.platform, move = move, types = state.types,
                direct_only = direct_only or order.direct_only, fixed = order.direct_only, flight_point = flight_point}, list, shot
        end
        -- 目的地只用于报告可接战。沿途重新按行走段选目标。
        if area then
            local area_list = area == shot and list or candidates_for(area)
            state.can_engage = space.coverage(area, area_list, c, facing) ~= nil
        end
        if a then directive_module.interchangeable(shot, list) end
        for _, mob in ipairs(list) do
            local status = env.aim(shot, c, mob, env.facing(), env.attack_terrain(), world)
            if status == "inside" then
                state.can_engage = true
                break
            end
        end
    end
    if a then shot.interchangeable, shot.intervening = nil, nil end
    if task.avoid_damage == false or not loadout.single or shot.projection_only then
        travel(state, env, "movement_priority")
        return
    end
    local route, route_reason = directive_module.escort_directive(task, world, env, move)
    if not route then
        travel(state, env, route_reason)
        return
    end
    route.assignment, route.audit, route.kind = a, state.audit, "escort"
    if contact and contact_dir == route.direction and band.target(a, contact, "primary")
        and (contact.x - c.x) * (contact.x - route.walk_to) <= 0 then
        route.contact_dir = contact_dir
        return route, {contact}, shot
    end
    return route, nil, shot
end

local function tick(state, env, task)
    local control = not env.task and read_control(env)
    if control and control.action == "cancel" and control.task_id == state.task_id then
        finish(state, env, "cancelled", "goal_cancelled")
        return true
    end
    if not task then
        state.jump = nil
        if state.task_id then
            state.task_missing_since = state.task_missing_since or env.now
            if env.now - state.task_missing_since > TASK_LOST_SECONDS then
                finish(state, env, "cancelled", "task_lost")
            else
                release_skill(env)
            end
        end
        return true
    end
    if state.finished_task_id and task.task_id == state.finished_task_id then
        release_skill(env)
        return true
    end
    if task.task_id ~= state.task_id then accept_task(state, task, env) end
    if not state.task_id then return true end
    if control and control.action == "cancel" and control.task_id == state.task_id then
        finish(state, env, "cancelled", "goal_cancelled")
        return true
    end
    -- 执行体可能先于下一轮调度看到配置，旧指令不可续按或在起跳后补打一拍。
    if not config.enabled(env.bot_root, "hunt") then
        finish(state, env, "failed", "hunt_disabled")
        return true
    end
    if state.type_error then
        finish(state, env, "failed", state.type_error)
        return true
    end
    state.task_missing_since = nil
    state.can_engage, state.hunt_count, state.hold_position, state.route_target_id = nil, nil, nil, nil
    if task.hold_input then
        release_skill(env)
        publish_state(state, env, "paused", "executor_recheck")
        return true
    end
    if task.positioning and env.now - state.progress_at > STALL_SECONDS then
        finish(state, env, "failed", state.reason == "attack_stance_unavailable" and state.reason or "attack_stalled")
        return true
    end
    local world = env.observe()
    if type(world) ~= "table" or world.ready ~= true
        or type(world.character) ~= "table" or type(world.character.x) ~= "number" then
        state.focus = nil
        release_skill(env)
        publish_state(state, env, "waiting_observation", "world_unavailable")
        return true
    end
    local character = world.character
    if state.params.positioning and state.stance and (not state.progress_x
        or math.abs(character.x - state.progress_x) + math.abs(character.y - state.progress_y) >= 24) then
        state.progress_at, state.progress_x, state.progress_y = env.now, character.x, character.y
    end
    -- 没有可比较的 HP 样本时，真实的 MP 消耗也表明角色在出手；重复提交意图本身不算进展。
    if not state.effect_recovery and next(state.pending_hits) and character.mp and state.last_mp and character.mp < state.last_mp then
        state.progress_at = env.now
    end
    state.last_mp = character.mp
    if type(character.hp) == "number" and character.hp <= 0 then
        finish(state, env, "failed", "character_dead")
        return true
    end
    if state.hp_floor > 0 and type(character.hp) == "number" and type(character.max_hp) == "number"
        and character.max_hp > 0 and character.hp / character.max_hp <= state.hp_floor then
        finish(state, env, "unsafe", "hp_floor")
        return true
    end
    state.dead_zone = state.dead_zone or dead_zone.new()
    if type(world.map_id) == "number" then dead_zone.observe(state.dead_zone, world.map_id) end
    if env.context and (task.hunt or task.mode == "area_continuous" or task.directive_topic) and not task.escort then
        focus.observe(env.context, state)
    end
    local directive, directive_reason, list, shot, resolve_reason
    if task.hunt then
        if world.map_id and world.map_id ~= task.map_id then
            finish(state, env, "failed", "map_changed")
            return true
        end
        if not env.task and world.map_id == task.map_id and world.scene_generation == task.scene_generation then protocol.ack(env, task) end
        directive, list, shot = prepare_hunt(state, task, world, env)
        if not directive then return true end
        task = state.params -- 本拍按指令使用站位或沿途防御策略，不改共享任务。
    else
        if task.escort and not task.skill_id and not task.proximity_range then
            local move = directive_module.movement(task, world, env)
            if move and move.phase == "displacing" then
                local clear = displacement.clear(world, move.x, move.motion_goal, move.floor_y)
                if not (clear and displacement.submit(state, env, move)) then release_skill(env) end
                local value = state_value(state, "travelling", "displacing")
                if clear and not move.motion_ready and displacement.ready(state, env, move) then
                    value.motion_task, value.motion_sample = move.task_id, move.sample
                end
                publish(env, protocol.state_topic("combat"), value)
                return true
            end
        end
        directive, directive_reason = directive_module.resolve(state, task, world, env)
    end
    if not directive then
        if task.escort then return travel(state, env, directive_reason) end
        if task.positioning and directive_reason == "map_mismatch" then
            finish(state, env, "failed", "map_changed")
            return true
        end
        release_skill(env)
        publish_state(state, env, "waiting_directive", directive_reason)
        return true
    end
    state.directive = directive
    -- 换目标不等上一发，也不把上一只怪稍后收到的伤害记到新目标上。
    for id, pending in pairs(state.pending_hits) do observe_hit(state, world, env, id, pending) end
    if state.effect_recovery and not character.action_idle then
        release_skill(env)
        publish_state(state, env, "waiting_position", "posture_busy")
        return true
    end
    state.effect_recovery = nil
    if task.escort and not shot and not task.proximity_range then
        shot, resolve_reason = env.resolve(character, world.inventory_info, task.skill_id)
        if not shot then return travel(state, env, resolve_reason) end
    end
    list = list or directive_module.candidates(world, directive, shot)
    local target = select_target(state, world, directive, list)
    if not target then
        if task.escort then return travel(state, env, "route_clear") end
        if task.hunt then
            release_skill(env)
            state.target_id, state.progress_at = nil, env.now
            publish_state(state, env, "area_empty", "target_gone")
            return true
        end
        if world.monsters_complete ~= true then
            release_skill(env)
            publish_state(state, env, "waiting_observation", "monsters_incomplete")
            return true
        end
        local former = find_mob(world, state.target_id)
        if former and former.active ~= false and directive.region
            and not directive_module.contains_region(directive.region, former.x, former.y) then
            finish(state, env, "lost", "target_left_region")
        else
            finish(state, env, state.engaged and "cleared" or "lost", "target_gone")
        end
        return true
    end
    -- 同一段上挡路怪仍在时续按，不把第一次意图当作已出手。改道和独立跑图仍需位移。
    local continuing = task.hunt and state.phase == "engaged" and state.target_id == target.object_id
    if task.escort and not continuing and not directive.contact_dir and state.last_shot_x
        and math.abs(character.x - state.last_shot_x) < ESCORT_STRIDE then
        return travel(state, env, "movement_priority")
    end
    state.target_id = target.object_id
    local facing = env.facing()
    if facing ~= "left" and facing ~= "right" then
        release_skill(env)
        publish_state(state, env, "need_facing", "facing_unknown")
        return true
    end
    if task.proximity_range and task.skill_id then
        -- 仅为显式 dev 代理保留；正常命令一律按当前角色、技能等级和背包决策。
        if character.mp and character.mp < 10 then
            if task.escort then return travel(state, env, "mp_insufficient") end
            finish(state, env, "need_escape", "mp_insufficient")
            return true
        end
        shot = {action = "skill", skill_id = task.skill_id, effects = {}}
    elseif not shot then
        shot, resolve_reason = env.resolve(character, world.inventory_info, task.skill_id)
    end
    if not shot then
        if task.escort then return travel(state, env, resolve_reason) end
        finish(state, env, resolve_reason == "mp_insufficient" and "need_escape" or "failed", resolve_reason)
        return true
    end
    state.skill_id = shot.skill_id
    if task.hunt then state.tactic = shot == directive.area and "area" or "single" end
    if state.assignment and task.escort then state.tactic = "escort" end
    if task.positioning and character.on_ground == false and state.stance then
        -- 已派出的跳跃、攀绳边交给移动执行体落地；空中不因临时射程变化撤掉路线。
        release_skill(env)
        publish_state(state, env, "positioning", state.reason)
        return true
    end
    local direction, range_status, range_reason, clearing
    if shot.close_only then
        direction = target.x < character.x and "left" or "right"
        range_status = math.abs(target.x - character.x) <= shot.close_only and math.abs(target.y - character.y) < 54
            and "inside" or "outside"
    elseif directive.turret_dir then
        direction, range_status = directive.turret_dir, "inside"
        state.tactic, state.hold_position = "turret", true
    elseif directive.safe_dir then
        direction, range_status = directive.safe_dir, "inside"
        state.tactic = "motion_clear"
    elseif directive.continuation then
        direction, range_status = facing, "inside"
        state.tactic = "sweep"
    elseif directive.contact_dir then
        direction, range_status = directive.contact_dir, "inside"
        state.tactic, state.hold_position = directive.clear and "clear_path" or state.technique.name, true
    elseif type(state.params.proximity_range) == "number" then
        -- 仅 dev 真机验收使用：没有已核验武器几何时，用同层距离/朝向做临时代理；
        -- 生产默认 verified，不能把该代理当原版命中依据。
        local dx, dy = target.x - character.x, target.y - character.y
        direction = dx >= 0 and "right" or "left"
        if math.abs(dx) > state.params.proximity_range or math.abs(dy) > PROXIMITY_VERTICAL then
            range_status, range_reason = "outside", "proximity_range"
        else
            range_status = "inside"
        end
    else
        -- 独立区域战斗仍限定允许替选的对象；全图狩猎的窗口只用于选目标。
        local continuous = (task.positioning or task.escort) and directive.mode == "area_continuous"
        if continuous and directive.types and not task.hunt and shot.effects[1].geometry.melee_guard then
            mob_filter.projectiles(shot, env.navigation(), directive.types, directive.region)
        end
        if continuous then directive_module.interchangeable(shot, list) end
        range_status, range_reason, direction =
            env.aim(shot, character, target, shot.area_direction or facing, env.attack_terrain(), world)
        -- 最近的怪可能贴身触发挥击。连续模式优先用当前能打中的其他候选，不改变锁定语义。
        if continuous and (range_status ~= "inside" or (task.hunt and task.positioning
            and not directive.focus_object_id and direction ~= facing)) then
            for _, other in ipairs(list) do
                if other ~= target and positioning.may_hit(shot, character, other) then
                    local status, why, face = env.aim(shot, character, other, facing, env.attack_terrain(), world)
                    if status == "inside" and (range_status ~= "inside" or face == facing) then
                        target, state.target_id = other, other.object_id
                        range_status, range_reason, direction = status, why, face
                        if not task.hunt or face == facing then break end
                    end
                end
            end
        end
        if task.hunt and task.positioning and state.sampled and next(state.priorities) and #list > 1
            and not directive.focus_object_id and range_status == "inside" and direction == facing then
            target = preferred_target(state, env, world, shot, list, target, facing)
            state.target_id = target.object_id
        end
        if state.focus and task.positioning and continuous and not directive.focus_object_id
            and range_status == "inside" and #list > 1 and not shot.area_direction then
            target, direction = cooperate(state, env, world, shot, list, target, direction, facing)
            state.target_id = target.object_id
        end
        if task.hunt and task.positioning and directive.area and shot ~= directive.area and range_status ~= "inside" then
            local best, _, dir = space.coverage(directive.area, list, character, facing)
            if best then
                shot, target, direction, range_status, range_reason = directive.area, best, dir, "inside", nil
                state.target_id, state.skill_id, state.tactic = best.object_id, shot.skill_id, "area"
            end
        end
        if task.hunt and task.positioning then
            local option, reason = hunt_effects.choose(state, env, task, list, shot, target, facing,
                range_status == "inside" and direction == facing)
            if reason then
                release_skill(env)
                publish_state(state, env, "waiting_observation", reason)
                return true
            end
            if option then
                shot, target, direction, range_status = option.shot, option.target, facing, "inside"
                state.target_id, state.skill_id, state.tactic = target.object_id, shot.skill_id, "multi_effect"
            end
        end
        -- 还打不到主攻时，可先从当前站位清掉挡路怪。没有出手窗口仍只为主攻找站位。
        local blockers
        local defend = task.hunt and task.positioning and task.avoid_damage ~= false
        if defend and range_status ~= "inside" then
            local route = directive_module.escort_directive(task, world, env, directive.move)
            if route then
                route.assignment, route.audit, route.kind = state.assignment, state.audit, "clear"
                blockers = directive_module.candidates(world, route, shot)
            end
        end
        -- 首拍还没有移动回报；若去站位要穿过另一只怪，先从脚下清障，不能直接把主攻报为受阻。
        if not blockers and continuous and not directive.direct_only and range_status == "outside"
            and (defend or not task.hunt and directive.types) then
            local types = not task.hunt and directive.types or nil
            blockers = directive_module.blockers(world, env.navigation(), target, types, shot,
                directive.region, facing, state.assignment, state.audit)
        end
        if blockers then
            local previous = shot.interchangeable
            if state.target_scope == "edge" then shot.interchangeable = nil end
            directive_module.interchangeable(shot, state.target_scope == "edge" and {} or list, blockers)
            table.sort(blockers, function(a, b) return distance_squared(a, character) < distance_squared(b, character) end)
            for _, blocker in ipairs(blockers) do
                local status, _, face = env.aim(shot, character, blocker, facing, env.attack_terrain(), world)
                if status == "inside" and face == facing then
                    if task.hunt then state.route_target_id = target.object_id end
                    target, state.target_id = blocker, blocker.object_id
                    range_status, range_reason, direction, clearing = status, nil, face, true
                    if task.hunt then state.tactic = "clear_path" end
                    break
                end
            end
            if not clearing and state.target_scope == "edge" then shot.interchangeable = previous end
        end
        direction = direction or facing
    end
    local stalled = task.hunt and task.positioning and env.now - state.progress_at > STALL_SECONDS
    if stalled and not state.hold_position then return blocked(state, env, "attack_stalled") end
    if task.hunt and task.positioning and not clearing and not directive.clear and not directive.direct_only then
        local side = target.x < character.x and "left" or "right"
        local risk = shot.pressure and shot.pressure[directive.contact_dir and side or direction]
        local entering = not risk and range_status == "outside" and motion.entering(shot, character, target, side)
        if not entering and not (risk and risk.separation) then state.motion_wait_id = nil end
        if risk and (range_status == "inside" or range_status == "variable" or range_reason == "out_of_range_x") then
            local point = not risk.separation and motion.retreat(world, env.navigation(), shot, target, risk, state.assignment)
            if point or risk.separation and motion.wait(state, character, risk.mob.object_id, env.now) then
                if stalled then return blocked(state, env, "attack_stalled") end
                release_skill(env)
                local tactic = point and "motion_retreat" or "motion_separate"
                if state.last_tactic ~= tactic then
                    event(env, "combat.motion", {task_id = state.task_id, tactic = tactic, target_id = target.object_id,
                        threat = risk.mob.object_id, vx = risk.mob.velocity.x, vy = risk.mob.velocity.y,
                        actor_vx = character.physics.velocity.x, actor_vy = character.physics.velocity.y,
                        step = risk.step, step_ms = character.physics.step_ms, gap = risk.gap, near = risk.near,
                        contact = risk.contact, x = character.x, to = point and point.x or nil})
                end
                state.stance, state.tactic, state.contact_id = point or nil, tactic, nil
                publish_state(state, env, point and "positioning" or "waiting_position", tactic)
                return true
            end
        end
        if entering and motion.wait(state, character, target.object_id, env.now) then
            release_skill(env)
            state.tactic = "motion_entering"
            publish_state(state, env, "waiting_position", "motion_entering")
            return true
        end
    end
    if state.hold_position then
        -- 驻守由指挥按实射复评；贴身解围不把没击退当作站位失败。
        state.progress_at, state.last_shot_x = env.now, nil
    end
    if range_status ~= "inside" then
        if task.escort then return travel(state, env, range_reason) end
        release_skill(env)
        if task.positioning then
            -- 几何已覆盖，重新搜索相邻几何点无法证明弹道会通。交给指挥跳过受阻对象，
            -- 未取得射线结果时保留观察，不把预算耗尽解释成遮挡。
            if task.hunt and target.can_fly == true then
                if range_status == "blocked" then return blocked(state, env, range_reason) end
                if range_reason == "terrain_clearance_unknown" then
                    -- 重扫和短暂缺样会撤销旧指令，但不能反复抹掉已经等过的时间。
                    -- 只累计相邻两拍都在同一窗口等弹道的活动时间，不把暂停算作受阻。
                    local wait = state.ray_wait
                    local scope = state.lease and state.lease.scope_seq
                    if not wait or wait.scope ~= scope or wait.platform ~= directive.platform or wait.skill ~= shot.skill_id then
                        wait = {scope = scope, platform = directive.platform, skill = shot.skill_id, elapsed = 0}
                        state.ray_wait = wait
                    end
                    if wait.at then wait.elapsed = wait.elapsed + env.now - wait.at end
                    wait.at = env.now
                    if wait.elapsed > STALL_SECONDS then return blocked(state, env, "attack_stalled") end
                    publish_state(state, env, "waiting_observation", range_reason)
                    return true
                end
            end
            if directive.fixed then return blocked(state, env, "attack_stance_unavailable") end
            -- 平台分工要求实际接地后才出手，不能启动只能在空中完成的跳镖。
            if task.hunt and not (state.assignment and state.assignment.platforms)
                and state.technique and state.technique.can_start and directive.move and state.jump_attempt ~= target.object_id
                and range_status ~= "blocked" and range_reason ~= "terrain_clearance_unknown" then
                local launch = state.technique.can_start(env.navigation(), character, target, shot, world, facing,
                    env.attack_terrain())
                if launch then
                    state.jump_seq = (state.jump_seq or 0) + 1
                    launch.id, launch.start = state.jump_seq, env.now
                    state.jump, state.jump_attempt, state.tactic = launch, target.object_id, state.technique.name or "jump_throw"
                    publish_state(state, env, "jump_throw", "waiting_launch")
                    return true
                end
            end
            if directive.direct_only then return blocked(state, env, "attack_stance_unavailable") end
            state.stance = positioning.plan(state, env, world, target, shot)
            if not state.stance and directive.area and shot ~= directive.area and target.can_fly ~= true then
                state.stance = positioning.plan(state, env, world, target, directive.area)
            end
            if state.stance then
                if task.hunt then state.tactic = state.stance.cross and "cross_platform" or "spacing" end
                publish_state(state, env, "positioning", range_reason)
            elseif task.hunt then
                return blocked(state, env, "attack_stance_unavailable")
            else
                publish_state(state, env, "waiting_position", "attack_stance_unavailable")
            end
        else
            publish_state(state, env, range_status, range_reason)
        end
        return true
    end
    if direction ~= facing then
        if task.escort then return travel(state, env, "movement_priority") end
        release_skill(env)
        publish_state(state, env, "need_facing", direction)
        return true
    end
    local caster, target_region = attack_region(shot, character, target, direction)
    if not task.escort and not clearing and not state.hold_position
        and dead_zone.covers(state.dead_zone, shot.skill_id or 0, caster, target_region) then
        release_skill(env)
        event(env, "combat.dead_zone_blocked", {
            task_id = state.task_id,
            skill_id = shot.skill_id or 0,
            target_id = state.target_id or 0,
        })
        if task.positioning then
            if directive.direct_only then return blocked(state, env, "dead_zone") end
            state.stance = positioning.plan(state, env, world, target, shot)
            if task.hunt and not state.stance then return blocked(state, env, "dead_zone") end
        end
        publish_state(state, env, state.stance and "positioning" or "need_position", "dead_zone")
        return true
    end
    if task.hunt and task.positioning and not clearing and not state.hold_position then
        state.jump_attempt = nil
        local graph = env.navigation()
        local here = terrain.platform_at(graph, character.x, character.y, graph.model.stand_height)
        local there = target.can_fly ~= true and terrain.platform_at(graph, target.x, target.y, 12)
        if here and there and here ~= there and not shot.coverage then state.tactic = "cross_platform" end
    end
    local ok, reason = swing(state, env, shot, direction, world, target)
    if ok == nil then return true end
    if not ok then
        finish(state, env, "failed", tostring(reason or "attack_rejected"))
        return true
    end
    if task.positioning and not clearing then focus.commit(env.context, state.focus, target) end
    publish_state(state, env, "engaged", "attacking")
    return true
end

local function run(state, env)
    local task = env.task or read_task(env)
    local sample = state.air_sample
    if sample then
        local game = env.context.game
        local feed = game.local_attacks
        if not feed or feed.status ~= "ok" or feed.scene_generation ~= sample.scene or env.now - sample.t > 1 then
            state.air_sample = nil
        elseif feed.last_seq > sample.seq then
            state.air_sample = nil
            local first = feed.events[sample.seq - feed.first_seq + 2]
            if first and first.seq == sample.seq + 1 and first.skill_id == sample.skill then
                local result = require("lib.hunt.combat").attack(first, sample.id)
                local hit = result.by_target[sample.id]
                game.log(("战斗跳跃 id=%d 技能%d 脚点%g→%g 出手%g 仍离地%s 目标伤害%s"):format(
                    sample.id, sample.skill, sample.source, sample.y, first.y or sample.y,
                    tostring(game.character.on_ground == false), hit and hit.damage or "未确认"))
            end
        end
    end
    -- 站位战斗的无进展预算只扣这次无法观察的活动时间，不能清零此前累计的等待。
    -- 即使复帧先看到任务过期，也不能把旧站位或旧攻击的未命中样本带进下一次决策。
    if state.task_id and not state.params.hunt and state.params.positioning and env.real_now and state.last_real_step
        and env.real_now - state.last_real_step >= protocol.TASK_TTL_MS / 1000 then
        state.progress_at = state.progress_at + (env.now - state.last_step)
        state.stance, state.pending_hits, state.last_state_at = nil, {}, nil
    end
    state.last_real_step, state.last_step = env.real_now, env.now
    state.sampled = nil
    tick(state, env, task)
    if state.ray_wait then
        if task and state.phase == "paused" and (state.reason == "monsters_incomplete"
            or state.reason == "weapon_unknown" or state.reason == "skill_range_unverified") then
            state.ray_wait.at = nil
        elseif state.ray_wait.at == env.now or state.reason == "attack_stalled" then
            -- 普通反馈只有半秒。给慢拍留下本轮尝试与失败证据，不带任何可用于输入的方向或落点。
            local stalled = state.reason == "attack_stalled"
            if task and task.rescan then
                publish(env, "agent.hunt.ray_wait", {task_id = state.task_id, hunt_version = state.hunt_order_version,
                    goal_id = state.goal_id, target_id = state.target_id, stalled = stalled}, protocol.RESULT_TTL_MS)
            end
            if stalled then state.ray_wait = nil end
        else
            state.ray_wait = nil
        end
    end
    if not state.sampled then M.reset_encounter(state) end
    if task and not task.hunt and state.task_id == task.task_id then protocol.ack(env, task) end
end

function M.feedback(state) return state_value(state, state.phase, state.reason) end

function M.step(state, env)
    if type(state) ~= "table" or type(env) ~= "table" then return false, "invalid_context" end
    env.now = tonumber(env.now) or 0
    local ok, result = pcall(run, state, env)
    if not ok then
        if state.params and state.params.hunt and protocol.is_budget_error(result) then
            release_skill(env)
            error(result, 0)
        end
        finish(state, env, "failed", "runtime_error")
        return false, tostring(result)
    end
    audit.flush(state, env)
    return true
end

return M
