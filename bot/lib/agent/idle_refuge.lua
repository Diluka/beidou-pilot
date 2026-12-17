-- 待机只在需要换位置时借用一次同图导航。没有外部命令、回执或战斗任务。
local config = require("lib.config")
local defaults = require("defaults")
local refuge = require("lib.refuge")
local protocol = require("lib.agent.protocol")
local movement_graph = require("lib.movement.graph")
local terrain = require("lib.terrain")
local world_module = require("lib.world")
local M = {}

local SCAN_INTERVAL, RETRY_SECONDS = 1, 10
-- V17 普通触怪后有 50 个 30ms 步的保护，保护期内不掉血不能证明落点已安全。
local CONTACT_PROTECTION = 1.5

local function alive(mob)
    return mob.active ~= false and (not mob.hp or mob.hp > 0) and (not mob.hp_percent or mob.hp_percent > 0)
end

local function choose(idle, world, data, ground_only)
    local c = world.character
    local target = idle.target
    -- 跳跃或攀绳中途撤销会把角色留在没有地面起点的位置。新指令和换图仍可立即取消。
    if target and c.on_ground == false then return target end
    if not c.x or not c.y or not world.monsters_complete or not world.mobs then return nil, "observation_unavailable" end
    if not data or data.status ~= "available" or not data.monster_spawns then return nil, "terrain_unavailable" end
    local threats = {}
    for _, mob in ipairs(world.mobs) do
        if alive(mob) then
            if not mob.x or not mob.y then return nil, "monster_unlocated" end
            threats[#threats + 1] = mob
        end
    end
    if #threats == 0 and #data.monster_spawns == 0 then return nil, "clear" end
    if not idle.graph then
        idle.graph = movement_graph.build(data, world.map_id, true)
        if not idle.graph then return nil, "terrain_unavailable" end
    end
    local graph = idle.graph
    for _, mob in ipairs(threats) do
        mob.platform = terrain.platform_at(graph, mob.x, mob.y, graph.model.stand_height)
    end
    -- 只接受最安全一档：无活怪、无刷点，且两者均无法步行或掉落到达。
    local risk = refuge.ranged_risk(graph, data.monster_spawns, threats)
    -- 怪物短时腾空可能无法投影，不能据此从安全平台跳下去找绳子。
    if not risk then return nil, "monster_unlocated" end
    local clear = refuge.contact_check(graph, risk, threats, defaults.idle_rope_clearance)
    local function usable(index)
        return risk[index] == 1 and not idle.failed["platform:" .. index] and clear(graph.platforms[index])
    end
    if target and target.platform and usable(target.platform) then return target end
    local here = c.on_ground and terrain.platform_at(graph, c.x, c.y, graph.model.stand_height)
    if here and usable(here) then return nil, "safe_platform", here end
    if idle.verify and (ground_only or not c.on_rope) then return nil, "unsafe" end

    local motion = c.movement or {}
    local options = {
        start_x = c.x, speed = motion.max_speed, max_jump_height = motion.max_jump_height,
        allow_overhead_drop = true, allow_walkoff_drop = true, current_attributes = true, action_penalty = 0.75,
    }
    if here and not target then
        local platforms, centers = {}, {}
        for index in pairs(risk) do
            if usable(index) then
                platforms[index] = true
                local p = graph.platforms[index]
                centers[index] = (p.left + p.right) / 2
            end
        end
        if next(platforms) then
            options.target_platforms = platforms
            if #graph.shortcuts > 0 then options.goal_x = centers end
            local _, _, selected = terrain.plan(graph, here, nil, options)
            if selected then return {kind = "platform", platform = selected} end
            options.target_platforms, options.goal_x = nil, nil
        end
    end

    if ground_only then
        if target then return nil, "target_unsafe" end
        return nil, here and "no_refuge" or "waiting_landing"
    end
    -- 绳上不能用脚下的平台投影判定到达。选点也避开尚未刷出的怪物位置。
    for _, spawn in ipairs(data.monster_spawns) do threats[#threats + 1] = spawn end
    local ropes, candidates = refuge.rope_candidates(graph, threats, idle.clearance, idle.failed, clear)
    if target then
        if target.rope and candidates[target.rope] then return target end
        return nil, "target_unsafe"
    end
    if c.on_rope and not c.on_ground then
        for _, rope in ipairs(graph.ropes) do
            local point = candidates[rope.index]
            if point and math.abs(c.x - rope.x) <= 10 and c.y >= math.min(rope.y1, rope.y2)
                and c.y <= math.max(rope.y1, rope.y2) then
                if math.abs(c.y - point.y) <= 6 then
                    if not clear(nil, c.x, c.y) or not refuge.rope_clear(rope, threats, idle.clearance, c.x, c.y) then
                        return nil, "no_refuge"
                    end
                    return nil, "safe_rope", rope.index
                end
                return {kind = "rope", rope = rope.index, x = point.x, y = point.y}
            end
        end
        return nil, "no_refuge"
    end
    if not here then return nil, "waiting_landing" end
    if #ropes > 0 then
        options.rope_targets = ropes
        local _, _, selected = terrain.plan(graph, here, nil, options)
        if selected then
            local point = candidates[selected]
            return {kind = "rope", rope = selected, x = point.x, y = point.y}
        end
    end
    return nil, "no_refuge"
end

-- 转职交接按原选点净空复核；换装只复核脚下或当前挂绳，不夺取狩猎目标。
function M.safe_here(ctx, world, point)
    local idle = {verify = true, clearance = point and point.clearance or 200, failed = {}}
    local _, reason, anchor = choose(idle, world, ctx.scene and ctx.scene.terrain, false)
    if point then return point.reason == reason and point.anchor == anchor end
    return reason == "safe_platform" or reason == "safe_rope"
end

-- nil 表示当前落点或场景资料不完整，既不放行窗口，也不据此走门或用卷。
-- 有怪图里的安全高台只是一处暂避点，不能替代整张图的风险判断。
function M.map_risk(ctx)
    local scene, game = ctx.scene, ctx.game
    local c, world = game.character, game.world
    if not scene or scene.map_id ~= world.map_id or scene.scene_generation ~= world.scene_generation
        or scene.character_id ~= c.id or not world.ready or world.dead or not c.hp or c.hp <= 0
        or not c.on_ground or not c.x or not c.y then return nil end
    local data, live = scene.terrain, game.scene
    if not data or data.status ~= "available" or not data.monster_spawns
        or not live or not live.monsters_complete or not live.monsters then return nil end
    if #data.monster_spawns > 0 then return true end
    for _, mob in ipairs(live.monsters) do
        if alive(mob) then return true end
    end
    return false
end

-- 调度器放键退出后其事实会被撤销。主控在交接前仍须用这一拍的怪物和地形复核地面落点。
function M.confirm_ground(ctx, point)
    local risk = M.map_risk(ctx)
    if risk == nil then return false end
    if not point then return not risk end
    local c = ctx.game.character
    if c.x ~= point.x or c.y ~= point.y or c.hp < point.hp then return false end
    local _, reason, anchor = choose({verify = true, failed = {}}, world_module.observe(ctx), ctx.scene.terrain, true)
    return reason == "clear" or reason == "safe_platform" and anchor == point.anchor
end

function M.step(ctx, env, epoch, advance, ground_only)
    -- CLI 通过已装载模块区分主控和执行体。只读安全复核不能让主控带上调度会话标记。
    local scheduler = require("lib.agent.scheduler")
    local state, now = ctx.state, env.now
    local idle, agent = state.idle_refuge, state.agent
    if not epoch and not idle then return end
    local scene, world, c = ctx.scene, ctx.game.world, ctx.game.character
    if not scene or not world or not world.ready or world.dead or not c or not c.hp or c.hp <= 0 then epoch = nil end
    if idle and (not epoch or idle.epoch ~= epoch or idle.map_id ~= scene.map_id
        or idle.generation ~= scene.scene_generation or idle.character_id ~= scene.character_id) then
        if idle.goal_id then scheduler.cancel_goal(agent, idle.goal_id, now) end
        state.idle_refuge, idle = nil, nil
    end
    if not epoch then return end
    if not idle then
        -- 换命令会重启空闲计时，但不会改变同一张图中已经实测的危险点。
        local history = state.refuge_history
        if not history or history.map_id ~= scene.map_id or history.generation ~= scene.scene_generation
            or history.character_id ~= scene.character_id then
            history = {map_id = scene.map_id, generation = scene.scene_generation, character_id = scene.character_id,
                failed = {}, hit = {}}
            state.refuge_history = history
        end
        local settings = config.read_values(config.root(ctx)) or {}
        local delay = tonumber(settings.idle_refuge_delay) or defaults.idle_refuge_delay
        if delay <= 0 and settings.manage_refuge == "1" then delay = defaults.idle_refuge_delay end
        local clearance = tonumber(settings.idle_rope_clearance) or defaults.idle_rope_clearance
        idle = {epoch = epoch, map_id = scene.map_id, generation = scene.scene_generation,
            character_id = scene.character_id, next_scan = advance and now or delay > 0 and now + delay or math.huge,
            failed = history.failed, hit = history.hit, clearance = clearance > 0 and clearance or defaults.idle_rope_clearance}
        state.idle_refuge = idle
    end
    if idle.goal_id then
        local result = scheduler.goal_status(agent, idle.goal_id)
        if result.state ~= "active" then
            if result.state == "failed" then
                local target = idle.target
                idle.failed[target.kind .. ":" .. (target.platform or target.rope)] = now + RETRY_SECONDS
            end
            -- 到达事件只证明移动结束，仍须从本拍位置和怪物复核。
            idle.goal_id, idle.target, idle.next_scan = nil, nil, now
        end
    end
    -- 到位后逐拍看 HP，不用移动累计损血，也不等到下次扫描才看（中间可能已补血）。
    local watch = idle.watch
    if watch then
        -- 击退离地的第一拍仍属于原点。落在别层、换绳或继续腾空后，不再把损血记到旧点。
        local airborne = c.on_ground == false and not c.on_rope
        local stationary = c.x == watch.x and c.y == watch.y
        local attached = watch.kind == "rope" and c.on_rope and not c.on_ground and c.x == watch.x
            or watch.kind == "platform" and c.on_ground and (stationary
                or terrain.platform_at(idle.graph, c.x, c.y, idle.graph.model.stand_height) == watch.anchor)
        -- 刚决定改道时角色可能仍停在原点；真正迈步后，同层沿途损血也不归给原点。
        if idle.target and not stationary then attached = false end
        if (attached or airborne) and c.hp < watch.hp then
            local repeat_hit = idle.hit[watch.key] ~= nil
            idle.hit[watch.key], idle.next_scan, idle.landing = now, now, nil
            if repeat_hit then
                idle.failed[watch.key], idle.watch = math.huge, nil
                env.event("idle.refuge", {reason = "repeated_hp_loss", anchor = watch.anchor, kind = watch.kind,
                    map_id = idle.map_id, hp_before = watch.hp, hp_after = c.hp})
            end
        end
        if not attached then idle.watch = nil end
        watch.hp = c.hp
    end
    if now < idle.next_scan then return end
    idle.next_scan = now + SCAN_INTERVAL
    for key, expiry in pairs(idle.failed) do
        if now >= expiry then idle.failed[key] = nil end
    end
    local target, reason, anchor = choose(idle, env.observe(), env.scene().terrain, ground_only)
    if reason == "safe_platform" or reason == "safe_rope" then
        local kind = reason == "safe_platform" and "platform" or "rope"
        local key = kind .. ":" .. anchor
        idle.watch = {key = key, kind = kind, anchor = anchor, hp = c.hp, x = c.x, y = c.y}
        if idle.hit[key] and now - idle.hit[key] <= CONTACT_PROTECTION then reason = "hp_loss" end
    elseif reason == "clear" then
        idle.watch = nil
    end
    if advance then
        -- 击退和镜头跟随都会改变脚本中心读到的按钮位置；连续两轮复核后才允许交接。
        local safe = reason == "safe_platform" or reason == "safe_rope" or ground_only and reason == "clear" and c.on_ground
        local last = idle.landing
        local stable = safe and last and last.reason == reason and last.anchor == anchor
            and last.x == c.x and last.y == c.y and c.hp >= last.hp
        local sample = {epoch = epoch, reason = reason or "moving", anchor = anchor,
            x = c.x, y = c.y, hp = c.hp, clearance = idle.clearance, ready = stable == true}
        idle.landing = safe and sample or nil
        ctx.shared.publish(protocol.REFUGE_TOPIC, sample, protocol.STATE_TTL_MS, "scene")
    end
    if target and target == idle.target then return end
    if idle.goal_id then
        scheduler.cancel_goal(agent, idle.goal_id, now)
        idle.goal_id, idle.target = nil, nil
    end
    if target then
        target.map_id, target.scene_generation = idle.map_id, idle.generation
        idle.goal_id, reason = scheduler.submit_goal(agent, {kind = "navigate", target = target,
            controller = env.controller, request_kind = advance and "advance_refuge" or "idle", epoch = epoch}, now)
        if idle.goal_id then
            idle.target, reason, anchor = target, "moving_" .. target.kind, target.platform or target.rope
        end
    end
    if reason ~= idle.reason or anchor ~= idle.anchor or target then
        idle.reason, idle.anchor = reason, anchor
        env.event("idle.refuge", {reason = reason, anchor = anchor, map_id = idle.map_id, goal_id = idle.goal_id})
    end
end

return M
