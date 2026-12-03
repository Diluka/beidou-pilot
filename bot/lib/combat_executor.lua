-- combat 执行体（P3 C2 首版）：只持有 skill 槽，对指定 object_id 目标执行攻击/技能。
--
-- 不写 move、不跳、不用物品；朝向/站位不满足时报告需要，由 Handler 组合 movement。
-- 观察/几何判定通过 env 注入，便于离线测试；入口用 lib.world + lib.hunt_range 实现。
local protocol = require("lib.agent.protocol")

local M = {}

local STATE_INTERVAL = 0.5
local HP_FLOOR_DEFAULT = 0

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
    env.publish(topic, value, ttl_ms or protocol.STATE_TTL_MS)
end

local function state_value(state, phase, reason)
    local value = {
        task_id = state.task_id,
        executor = "combat",
        phase = phase or state.phase or "idle",
        target_id = state.target_id or 0,
        attacks = state.attacks or 0,
    }
    if reason ~= nil then value.reason = tostring(reason) end
    return value
end

local function publish_state(state, env, phase, reason)
    state.phase = phase or state.phase
    if not state.task_id then return end
    if state.last_state_at and env.now - state.last_state_at < STATE_INTERVAL then return end
    state.last_state_at = env.now
    publish(env, protocol.state_topic("combat"), state_value(state, phase, reason), protocol.STATE_TTL_MS)
end

local function release_skill(env)
    local api = env.player
    if api and type(api.skill) == "function" then api.skill(nil) end
end

local function finish(state, env, status, reason)
    local task_id = state.task_id
    release_skill(env)
    if task_id then
        local value = {
            task_id = task_id,
            executor = "combat",
            status = status,
            reason = reason or "",
            target_id = state.target_id or 0,
            attacks = state.attacks or 0,
        }
        event(env, protocol.result_topic("combat"), value)
        event(env, "combat.result", value)
    end
    state.finished_task_id = task_id
    state.task_id, state.target_id, state.status = nil, nil, nil
    state.phase, state.attacks, state.engaged = "idle", 0, false
    state.pending_facing, state.last_state_at = nil, nil
end

local function accept_task(state, fact, env)
    if state.finished_task_id and state.finished_task_id ~= fact.task_id then
        state.finished_task_id = nil
    end
    if state.task_id and state.task_id ~= fact.task_id then
        finish(state, env, "cancelled", "superseded")
    end
    state.task_id = fact.task_id
    state.target_id = tonumber(fact.target_id) or 0
    state.target_kind = fact.target_kind or "object"
    state.radius = tonumber(fact.radius) or 300
    state.range_policy = fact.range_policy or "verified"
    state.proximity_range = tonumber(fact.proximity_range) or 90
    state.attack_mode = fact.attack_mode
    state.skill_id = tonumber(fact.skill_id)
    state.hp_floor = tonumber(fact.hp_floor) or HP_FLOOR_DEFAULT
    state.max_attacks = tonumber(fact.max_attacks)
    state.phase, state.attacks, state.engaged = "starting", 0, false
    state.pending_facing, state.last_state_at = nil, nil
    publish(env, protocol.ack_topic("combat"), {
        task_id = state.task_id,
        executor = "combat",
        session_id = tostring(env.script_id or ""),
        state = "running",
    }, protocol.ACK_TTL_MS)
    event(env, "combat.accept", {task_id = state.task_id, target_id = state.target_id})
    return true
end

local function read_task(env)
    local fact = env.read(protocol.task_topic("combat"))
    if type(fact) ~= "table" or type(fact.value) ~= "table" then return nil end
    local value = fact.value
    if value.executor ~= "combat" or type(value.task_id) ~= "string" then return nil end
    return value
end

local function read_control(env)
    local fact = env.read(protocol.control_topic("combat"))
    if type(fact) ~= "table" or type(fact.value) ~= "table" then return nil end
    return fact.value
end

local function target_dead(mob)
    if not mob then return true end
    if mob.active == false then return true end
    if type(mob.hp_percent) == "number" and mob.hp_percent <= 0 then return true end
    return false
end

local function distance_squared(left, right)
    local dx, dy = left.x - right.x, left.y - right.y
    return dx * dx + dy * dy
end

local function find_target(state, world)
    if type(world.mobs) ~= "table" then return nil end
    if state.target_kind == "nearest" and (not state.target_id or state.target_id == 0) then
        local character = world.character
        local radius = state.radius or 300
        local best, best_distance
        for _, mob in ipairs(world.mobs) do
            if mob.active ~= false and not target_dead(mob)
                and type(mob.x) == "number" and type(mob.y) == "number" and character then
                local d = distance_squared(mob, character)
                if d <= radius * radius and (not best or d < best_distance) then
                    best, best_distance = mob, d
                end
            end
        end
        return best
    end
    for _, mob in ipairs(world.mobs) do
        if tonumber(mob.object_id) == state.target_id then return mob end
    end
    return nil
end

local function swing(state, env, shot)
    local api = env.player
    if not api then return false end
    if shot.action == "skill" then
        local ok, reason = api.skill(shot.skill_id)
        if ok == false then return false, reason or "skill_rejected" end
    else
        local ok, reason = api.attack()
        if ok == false then return false, reason or "attack_rejected" end
    end
    state.engaged = true
    state.attacks = (state.attacks or 0) + 1
    if not state.attack_event_at or env.now - state.attack_event_at >= 1 then
        state.attack_event_at = env.now
        event(env, "combat.attack", {
            task_id = state.task_id,
            target_id = state.target_id,
            action = shot.action,
            skill_id = shot.skill_id,
            direction = state.pending_facing,
        })
    end
    return true
end

local function tick(state, env)
    local task = read_task(env)
    local control = read_control(env)
    if control and control.action == "cancel" and control.task_id == state.task_id then
        finish(state, env, "cancelled", "goal_cancelled")
        return true
    end
    if not task and state.task_id then
        state.task_missing_since = state.task_missing_since or env.now
        if env.now - state.task_missing_since > 2 then
            finish(state, env, "cancelled", "task_lost")
        end
        return true
    end
    if not task then return true end
    if state.finished_task_id and task.task_id == state.finished_task_id then
        release_skill(env)
        return true
    end
    if task.task_id ~= state.task_id then accept_task(state, task, env) end
    if not state.task_id then return true end
    local world = env.observe()
    if type(world) ~= "table" or world.ready ~= true
        or type(world.character) ~= "table" or type(world.character.x) ~= "number" then
        release_skill(env)
        publish_state(state, env, "waiting_observation", "world_unavailable")
        return true
    end
    local mob = find_target(state, world)
    if mob and state.target_kind == "nearest" then state.target_id = tonumber(mob.object_id) or state.target_id end
    if not mob then
        if world.monsters_complete == false then
            release_skill(env)
            publish_state(state, env, "waiting_observation", "monsters_incomplete")
            return true
        end
        finish(state, env, state.engaged and "cleared" or "lost", "target_gone")
        return true
    end
    if target_dead(mob) then
        finish(state, env, "cleared", "target_dead")
        return true
    end
    local character = world.character
    if type(character) ~= "table" or type(character.x) ~= "number" then
        finish(state, env, "failed", "character_unavailable")
        return true
    end
    local hp_known = type(character.hp) == "number"
    if hp_known and character.hp <= 0 then
        finish(state, env, "failed", "character_dead")
        return true
    end
    if state.hp_floor > 0 and hp_known and type(character.max_hp) == "number" and character.max_hp > 0
        and character.hp / character.max_hp <= state.hp_floor then
        finish(state, env, "unsafe", "hp_floor")
        return true
    end
    local facing = env.facing()
    if facing ~= "left" and facing ~= "right" then
        release_skill(env)
        finish(state, env, "failed", "facing_unknown")
        return true
    end
    if state.range_policy == "proximity" then
        -- 仅 dev 验收使用：没有已核验武器几何时，用同层距离/朝向做临时代理；
        -- 生产路径默认 verified，不能把该代理当原版命中依据。
        local dx, dy = mob.x - character.x, mob.y - character.y
        local direction = dx >= 0 and "right" or "left"
        if math.abs(dx) > state.proximity_range or math.abs(dy) > 60 then
            finish(state, env, "out_of_range", "proximity_range")
            return true
        end
        if direction ~= facing then
            release_skill(env)
            state.pending_facing = direction
            finish(state, env, "need_facing", direction)
            return true
        end
        local ok, reason = swing(state, env, {action = "attack"})
        if not ok then
            finish(state, env, "failed", tostring(reason or "attack_rejected"))
            return true
        end
        publish_state(state, env, "engaged", "attacking")
        return true
    end
    local config = env.config()
    local shot, resolve_reason = env.resolve(config, character, env.inventory())
    if not shot or shot.status == "unknown" or not shot.action then
        finish(state, env, "failed", "attack_unavailable:" .. tostring(resolve_reason or shot and shot.reason))
        return true
    end
    local range_status, range_reason, direction =
        env.aim(shot, character, mob, facing, env.attack_terrain(), world)
    if range_status == "inside" then
        local aim = direction or facing
        if aim ~= facing then
            release_skill(env)
            state.pending_facing = aim
            publish_state(state, env, "need_facing", "facing")
            finish(state, env, "need_facing", aim)
            return true
        end
        state.pending_facing = nil
        local ok, reason = swing(state, env, shot)
        if not ok then
            finish(state, env, "failed", tostring(reason or "attack_rejected"))
            return true
        end
        publish_state(state, env, "engaged", "attacking")
        return true
    end
    release_skill(env)
    if range_status == "settling" then
        publish_state(state, env, "waiting_position", tostring(range_reason))
        return true
    end
    if range_status == "outside" then
        finish(state, env, "out_of_range", tostring(range_reason or "outside"))
        return true
    end
    finish(state, env, "failed", "attack_range_unverified:" .. tostring(range_reason or "unknown"))
    return true
end

function M.step(state, env)
    if type(state) ~= "table" or type(env) ~= "table" then return false, "invalid_context" end
    env.now = tonumber(env.now) or 0
    local ok, result = pcall(tick, state, env)
    if not ok then
        finish(state, env, "failed", "runtime_error")
        return false, tostring(result)
    end
    return true
end

return M
