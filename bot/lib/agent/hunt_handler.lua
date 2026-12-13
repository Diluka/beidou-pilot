-- Hunt 只负责在当前地图指挥。整场只申请一次 move 和 skill，两个执行体
-- 读取同一条指令；清空、到达、暂时受阻均是阶段反馈，不是任务终态。
local protocol = require("lib.agent.protocol")
local orders = require("lib.agent.hunt_order")
local terrain = require("lib.terrain")
local movement_graph = require("lib.movement.graph")
local skills = require("lib.combat.skills")
local mob_filter = require("lib.combat.mob_filter")
local fields = require("lib.hunt.fields")
local M = {}

local SCAN_INTERVAL, REDIRECT_COOLDOWN = 0.5, 2
local SKIP_SECONDS, SCOUT_DELAY, REST_SECONDS = 8, 2, 5

function M.start(goal)
    local spec = goal.spec
    local types, reason = mob_filter.parse(spec.mob_ids)
    if reason then error(reason) end
    local common = {
        hunt = true, directive_topic = orders.TOPIC, request_id = spec.request_id,
        map_id = spec.map_id, scene_generation = spec.scene_generation,
        hp_floor = spec.hp_floor, skill_id = spec.skill_id, area_skill_id = spec.area_skill_id,
        avoid_damage = spec.avoid_damage, mob_ids = spec.mob_ids,
    }
    goal.runtime = {version = 0, skipped = {}, excluded = {}, visited = {}, types = types}
    return {
        {executor = "movement", slots = {"move"}, params = common},
        {executor = "combat", slots = {"skill"}, params = common},
    }
end

function M.on_result(_, _, result)
    -- 任一执行体真正退出都不能让另一个独自运行。
    return {status = "failed", reason = result.reason or result.status}
end

local function feedback(env, order, role)
    local fact = env.read(protocol.state_topic(role))
    local value = fact and fact.value
    if value and value.goal_id == order.goal_id and value.request_id == order.request_id
        and value.task_id == order[role .. "_id"] and value.hunt_version == order.version then
        return value
    end
end

local function issue(goal, env, phase, reason, field)
    local s, spec = goal.runtime, goal.spec
    s.version = s.version + 1
    local order = {
        goal_id = goal.id, request_id = spec.request_id, movement_id = goal.tasks[1], combat_id = goal.tasks[2],
        map_id = spec.map_id, scene_generation = spec.scene_generation, version = s.version,
        phase = phase, reason = reason,
    }
    if field then
        order.platform, order.count = field.platform, field.count
        order.x, order.y, order.leave_rope = field.x, field.y, field.leave_rope
        if phase ~= "scout" then
            order.mode, order.local_area = "area_continuous", field.local_area
            order.region_left, order.region_right = field.left, field.right
            order.region_top, order.region_bottom = field.top, field.bottom
            local ids = {}
            for id, until_time in pairs(s.skipped) do
                if until_time > env.now then ids[#ids + 1] = string.format("%d", id) end
            end
            if #ids > 0 then order.skip_ids = table.concat(ids, ",") end
        end
    end
    s.order, s.field, s.next_scan = order, field, env.now + SCAN_INTERVAL
    s.challenger, s.empty, s.deferred = nil, false, false
    if phase == "fight" or phase == "travel" then s.visited, s.scout_at = {}, nil end
    env.event("hunt.decision", order, {level = "normal", ttl_ms = protocol.RESULT_TTL_MS})
end

local function nearby(goal, env, c, platform)
    issue(goal, env, "fight", "nearby", {local_area = true, platform = platform,
        left = c.x - 200, right = c.x + 200, top = c.y - 120, bottom = c.y + 120})
end

local function preferences(s, env)
    for id, expiry in pairs(s.skipped) do
        if expiry <= env.now then s.skipped[id] = nil end
    end
    for i = #s.excluded, 1, -1 do
        if s.excluded[i].expiry <= env.now then table.remove(s.excluded, i) end
    end
    local motion = env.movement() or {}
    return {speed = motion.max_speed and motion.max_speed > 0 and motion.max_speed or nil,
        max_jump_height = motion.max_jump_height and motion.max_jump_height > 0 and motion.max_jump_height or nil,
        skip_ids = s.skipped, exclude = s.excluded, blocked = s.blocked, types = s.types}
end

local function select_next(goal, env, world, shot, here, options, reason)
    local s = goal.runtime
    options.best_only = true
    local best = fields.scan(s.graph, world, shot, options)[1]
    if best then
        issue(goal, env, best.eta == 0 and "fight" or "travel", reason or "field_selected", best)
        return
    end
    -- 客户端列表为空不等于全图清空。静态出生点只做一圈探路，不计入密度。
    s.visited[here] = true
    s.scout_at = s.scout_at or env.now + SCOUT_DELAY
    if env.now >= s.scout_at then
        local next_point = fields.scout(s.graph, world, s.spawns, s.visited, options)
        if next_point then
            s.visited[next_point.platform] = true
            issue(goal, env, "scout", "scouting", next_point)
            return
        end
        s.visited, s.scout_at = {}, env.now + REST_SECONDS
    end
    local waiting = s.types and "no_matching_monsters" or "no_monsters"
    for _, mob in ipairs(world.mobs) do
        if (not s.types or s.types[mob.template_id]) and mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0) then
            waiting = "no_reachable_field"
            break
        end
    end
    if not s.order or s.order.phase ~= "wait" or s.order.reason ~= waiting then issue(goal, env, "wait", waiting) end
end

local function challenger(current, candidates)
    -- 只比较尚需付出的路程。怪数不减，每多一只暂按值得多走两秒估算。
    local best, gain
    for _, other in ipairs(candidates) do
        if other.count >= current.count and not fields.same(current, other) then
            local value = 2 * (other.count - current.count) + current.eta - other.eta
            if value >= 4 and (not gain or value > gain) then best, gain = other, value end
        end
    end
    return best
end

local function reassess(goal, env, world, shot, here, move, fight, options)
    local s = goal.runtime
    local current, reason = fields.refresh(s.graph, world, shot, s.field, options)
    if not current then
        s.challenger = nil
        if reason == "empty" and not s.empty then s.empty = true; return end
        if not move.can_redirect then return end
        if reason ~= "empty" then
            s.field.expiry = env.now + SKIP_SECONDS
            table.insert(s.excluded, s.field)
        end
        return select_next(goal, env, world, shot, here, options, reason == "empty" and "field_empty" or "route_blocked")
    end
    s.empty = false
    -- ETA 为零可能只是预计几何重叠；提前交接必须由战斗核实弹道。
    if move.can_redirect and (fight.can_engage or move.phase == "arrived") then
        return issue(goal, env, "fight", "field_selected", current)
    end
    options.min_count = current.count
    local better = challenger(current, fields.scan(s.graph, world, shot, options))
    if move.can_redirect and better and s.challenger and fields.same(s.challenger, better)
        and env.now >= (s.redirect_at or 0) then
        s.redirect_at = env.now + REDIRECT_COOLDOWN
        return issue(goal, env, better.eta == 0 and "fight" or "travel", "better_field", better)
    end
    -- 同一群可能有多个近似等价的跨层落点。原落点仍能接战，或尚未到达
    -- 最后一段平台时，不因怪物来回走动而重启长途路线。换区不受此限制。
    if not better and move.can_redirect and current.eta > 0 and env.now >= (s.adjust_at or 0)
        and (math.abs(current.x - s.field.x) >= 48 or math.abs(current.y - s.field.y) >= 24)
        and (here == terrain.platform_at(s.graph, s.field.x, s.field.y, 12)
            or here == terrain.platform_at(s.graph, current.x, current.y, 12))
        and not fields.covers(s.graph, world, shot, s.field, current) then
        s.adjust_at = env.now + REDIRECT_COOLDOWN
        return issue(goal, env, "travel", "field_moved", current)
    end
    s.challenger = better
end

local function decide(goal, env, world, shot, here, move, fight)
    local s = goal.runtime
    local phase = s.order and s.order.phase
    if phase == "paused" and s.resume then
        local saved = s.resume
        if saved.phase == "travel" and #fields.members(s.graph, world, saved.field, s.skipped, s.types) == 0 then
            if not s.empty then s.empty = true; s.next_scan = env.now + SCAN_INTERVAL; return end
            if env.now < s.next_scan then return end
            s.resume = nil
            return select_next(goal, env, world, shot, here, preferences(s, env), "field_empty")
        end
        s.resume = nil
        return issue(goal, env, saved.phase, saved.reason, saved.field)
    end
    if not phase or phase == "paused" then return nearby(goal, env, world.character, here) end
    if not move or not fight then return end
    local blocked = move.phase == "blocked" or fight.phase == "blocked"
    if s.order.skip_ids and move.can_redirect and not blocked then
        for _, expiry in pairs(s.skipped) do
            if expiry <= env.now then
                preferences(s, env)
                return issue(goal, env, phase, "field_selected", s.field)
            end
        end
    end
    if phase == "fight" and not blocked and fight.phase ~= "area_empty" then
        s.empty = false
        return
    end
    if not move.can_redirect and not blocked and phase ~= "travel" then return end
    -- 关键动作中只记录候选。安全落地后立刻从真实位置重算，决不照搬空中路线。
    local landed = s.deferred and move.can_redirect
    if not blocked and not landed and not fight.can_engage and env.now < s.next_scan then return end
    s.deferred = not move.can_redirect
    s.next_scan = env.now + SCAN_INTERVAL
    local options = preferences(s, env)
    if phase == "fight" then
        if blocked then
            local id = fight.phase == "blocked" and fight.target_id or move.target_id
            if id and id > 0 and not s.skipped[id] then
                s.skipped[id] = env.now + SKIP_SECONDS
                return issue(goal, env, "fight", "attack_stalled", s.field)
            end
        elseif not s.empty then
            s.empty = true
            return
        end
    elseif phase == "travel" then
        if not blocked then return reassess(goal, env, world, shot, here, move, fight, options) end
        s.field.expiry = env.now + SKIP_SECONDS
        table.insert(s.excluded, s.field)
    elseif phase == "scout" and not blocked then
        if move.phase == "arrived" then return select_next(goal, env, world, shot, here, options) end
        -- 探路途中发现真实候选就接战或改去那一群；没有则保持当前探路目的地。
        options.best_only = true
        local best = fields.scan(s.graph, world, shot, options)[1]
        if best then issue(goal, env, best.eta == 0 and "fight" or "travel", "field_selected", best) end
        return
    end
    return select_next(goal, env, world, shot, here, options, blocked and "route_blocked" or nil)
end

local function pause(goal, env, reason)
    local s, order = goal.runtime, goal.runtime.order
    if order and order.phase ~= "paused" then
        s.resume = {phase = order.phase, reason = order.reason, field = s.field}
    end
    if not order or order.phase ~= "paused" or order.reason ~= reason then issue(goal, env, "paused", reason) end
end

local function direct(goal, env)
    local spec, s = goal.spec, goal.runtime
    local world = env.observe()
    local c = world.character
    if not world.ready or not c or not world.map_id or not world.scene_generation then
        return pause(goal, env, "world_unavailable")
    end
    if world.map_id ~= spec.map_id or world.scene_generation ~= spec.scene_generation then return "map_changed" end
    if c.id ~= spec.character_id then return "character_changed" end
    if not c.hp or not c.max_hp or c.max_hp <= 0 or not c.x or not c.y then return pause(goal, env, "world_unavailable") end
    if c.hp <= 0 then return "character_dead" end
    if c.hp <= spec.hp_floor * c.max_hp then return "hp_floor" end
    if world.monsters_complete ~= true or not world.mobs then return pause(goal, env, "monsters_incomplete") end
    local loadout, reason = skills.loadout(c, world.inventory_info, spec)
    if not loadout then return pause(goal, env, reason) end
    -- 选场优先从单攻能打到的位置接战，只有另一项能覆盖时再换范围。
    local shot = loadout.single or loadout.area
    if loadout.single then shot.alternate = loadout.area end
    if not s.graph then
        local scene = env.scene()
        local data = scene and scene.terrain
        if not data or data.status ~= "available" then return pause(goal, env, "terrain_unavailable") end
        s.graph = movement_graph.build(data, world.map_id)
        if not s.graph then return pause(goal, env, "terrain_unavailable") end
        s.spawns = {}
        for _, spawn in ipairs(data.monster_spawns or {}) do
            if not s.types or s.types[spawn.template_id] then s.spawns[#s.spawns + 1] = spawn end
        end
    end
    local move = s.order and feedback(env, s.order, "movement")
    local fight = s.order and feedback(env, s.order, "combat")
    if move and move.blocked_edges ~= s.blocked_edges then
        s.blocked_edges, s.blocked = move.blocked_edges, {}
        for edge in (s.blocked_edges or ""):gmatch("[^,]+") do s.blocked[edge] = true end
    end
    if not c.on_ground then
        -- 绳上没有落点或长时间未接地时，没有可用的地面起点供再次选路。
        if move and move.phase == "blocked" then return move.reason or "route_blocked" end
        if s.order and s.order.phase == "travel" and move and fight and env.now >= s.next_scan then
            -- 暂以最近脚下平台估算优先级，落地前不提交转向。
            move.can_redirect = false
            s.deferred, s.next_scan = true, env.now + SCAN_INTERVAL
            reassess(goal, env, world, shot, nil, move, fight, preferences(s, env))
        end
        if not s.order or s.order.phase == "paused" or s.order.phase == "wait" then
            if c.on_rope then
                s.resume = nil
                issue(goal, env, "scout", "scouting", {x = c.x, y = c.y, leave_rope = true})
            else
                pause(goal, env, "movement_priority")
            end
        end
        return
    end
    local here = terrain.platform_at(s.graph, c.x, c.y, s.graph.model.stand_height)
    if not here then return pause(goal, env, "terrain_unavailable") end
    decide(goal, env, world, shot, here, move, fight)
end

function M.update(goal, env)
    local reason = direct(goal, env)
    if reason then return {status = "failed", reason = reason} end
    local ok, why = env.publish(orders.TOPIC, goal.runtime.order, protocol.STATE_TTL_MS)
    if ok == false then return {status = "failed", reason = why or "directive_unavailable"} end
end

return M
