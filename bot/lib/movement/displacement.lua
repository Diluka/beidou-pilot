-- 只给已有步行段定价，不借技能增加地形可达边。两侧都要留出起步与落地纠偏空间。
local ordinary = require("lib.movement.round_trip")
local resources = require("lib.agent.condition_skills")
local M = {}
local blink, flash = 2201002, 4111006

-- #929 原版双向样本：只启用实测等级和运动档。二段跳从起跳计，不能把冲量当距离。
local function available(c, id, airborne)
    if not c or not c.movement or not c.skills or not c.skills_complete or not c.action_idle
        or c.on_rope ~= false or c.on_ground ~= (not airborne) or not c.hp or c.hp <= 0
        or c.buffs_status ~= "ok" or not c.buffs or not c.mp or not c.job then return end
    local skill = c.skills[tostring(id)]
    local row = skill and skill.resource
    if not row or skill.level ~= 20 or row.mpCon ~= 13 or (id == blink and row.range ~= 150) then return end
    local active = {}
    for _, buff in ipairs(c.buffs) do active[buff.stat] = buff end
    if active.STUN or active.SEAL or active.MONSTER_RIDING or active.CONCENTRATE or active.INFINITY then return end
    -- 没有被动耗蓝系数资料时不假设为零。每段各核一次，返程不预留第三次。
    if resources.mp_percent(c, {}, active) ~= 100 or c.mp < row.mpCon then return end
    local m = c.movement
    if m.model ~= "v17_normal_continuous_v1" then return end
    if m.effective_speed == 100 and m.effective_jump == 100 then
        if id == blink then return row.range, 180, 230 end
        if id == flash then return 269, 740, 410 end
    elseif id == flash and m.effective_speed == 140 and m.effective_jump == 120 then
        return 324, 850, 480
    end
end

-- 普通图保留 M2 路线。位移仅在连续平地的无遮挡走廊上替换一段直走。
local function corridor(g, platform, x, y, goal, height)
    local lo, hi = math.min(x, goal) - 32, math.max(x, goal) + 32
    local p = g.platforms[platform]
    if lo < p.left or hi > p.right then return false end
    local covered = lo
    for i = 1, #p.segments, 4 do
        local seg = p.segments
        if seg[i] <= hi and seg[i+1] >= lo then
            if seg[i] > covered or seg[i+2] ~= y or seg[i+3] ~= y then return false end
            covered = math.max(covered, seg[i+1])
        end
    end
    if covered < hi then return false end
    for i = 1, #g.walls, 3 do
        if g.walls[i] >= lo and g.walls[i] <= hi and g.walls[i+1] <= y and g.walls[i+2] >= y-height then return false end
    end
    for i, other in ipairs(g.platforms) do
        if i ~= platform and other.left <= hi and other.right >= lo then
            local s = other.segments
            for j = 1, #s, 4 do
                if s[j] <= hi and s[j+1] >= lo and math.min(s[j+2],s[j+3]) <= y+12
                    and math.max(s[j+2],s[j+3]) >= y-height then return false end
            end
        end
    end
    return true
end

function M.estimate(graph, c, platform, x, blocked, permitted, max_expansions)
    local trip, reason = ordinary.estimate(graph, c, platform, x, blocked, max_expansions)
    if not trip or not permitted or trip.from_platform ~= platform or reason and reason ~= "buff_expiring" then
        return trip, reason
    end
    for _, id in ipairs({blink, flash}) do
        local span, duration, minimum = available(c, id, false)
        local distance = math.abs(x - c.x)
        if span and distance >= minimum and corridor(graph, platform, c.x, c.y, x, id == blink and 32 or 160) then
            local ms = duration + math.ceil((distance-span) * 1000 / c.movement.max_speed)
            if ms < trip.out_ms and (not trip.back_ms or ms < trip.back_ms) then
                if trip.valid_ms and (2*ms >= trip.valid_ms or c.mp < 2*c.skills[tostring(id)].resource.mpCon) then
                    return trip, reason
                end
                trip.reason = nil
                trip.walk_ms, trip.walk_back_ms = trip.out_ms, trip.back_ms
                local cost = c.skills[tostring(id)].resource.mpCon
                local both = c.mp >= 2 * cost
                trip.out_ms, trip.back_ms = ms, both and ms or trip.walk_back_ms
                trip.total_ms = ms + trip.back_ms
                trip.skill_id, trip.mp, trip.span = id, both and 2 * cost or cost, span
                trip.direction = x < c.x and "left" or "right"
                return trip
            end
        end
    end
    return trip, reason
end

-- 近处有威胁时保留原减伤攻击的机会，不用同图远处的怪阻塞通行。
function M.clear(world, x, goal, y)
    if not world.monsters_complete then return false end
    local left, right = math.min(x,goal)-120, math.max(x,goal)+120
    for _, mob in ipairs(world.mobs) do
        if mob.active ~= false and (not mob.x or not mob.y or mob.x >= left and mob.x <= right
            and mob.y >= y-240 and mob.y <= y+120) then return false end
    end
    return true
end

-- movement 只按方向和跳，技能槽由同一导航任务的 combat 持有。
function M.step(d, env, c, hurt, authorized)
    local t, p = env.now - d.start, env.player
    local sign = d.direction == "right" and 1 or -1
    local dx = (c.x-d.x)*sign
    if hurt or not c.movement or c.movement.max_speed ~= d.speed or c.movement.max_jump_height ~= d.height
        or t > 1.6 or dx < -8 or c.on_rope or env.dialog_open then d.aborted = true end
    if d.aborted then
        p.jump(false); p.move(nil)
        return false, "interrupted"
    end
    p.move(d.direction)
    if d.launch then
        p.jump(false)
        local elapsed = env.now-d.launch
        if c.on_ground and (elapsed >= 0.25 or dx-d.run >= d.span-18) then
            local observed = c.platform == d.from_platform and math.abs(dx-d.run-d.span) <= 65
            return false, observed and "landing_observed" or "landing_unconfirmed"
        end
        d.ready = d.skill_id == flash and not c.on_ground and elapsed >= 0.10 and elapsed <= 0.22
            or d.skill_id == blink and elapsed <= 0.12 and c.on_ground and dx-d.run <= 18
    elseif not c.on_ground or c.platform ~= d.from_platform or t > 0.5 then
        return false, "launch_unavailable"
    elseif t >= 0.26 and dx >= 12 and env.facing() == d.direction then
        if not authorized then return false, "skill_unavailable" end
        d.launch, d.run, d.ready = env.now, dx, d.skill_id == blink
        if d.skill_id == flash then p.jump() end
    end
    return true
end

function M.ready(state, env, move)
    local c, id = env.character, move.motion_skill
    if state.motion_task == move.task_id or not env.real_now or not move.sample
        or (state.motion_at and env.real_now-state.motion_at < 0.8)
        or not available(c, id, move.motion_ready and id == flash) or c.hp < move.launch_hp
        or c.movement.max_speed ~= move.speed or c.movement.max_jump_height ~= move.height
        or env.real_now < move.sample or env.real_now-move.sample > 0.08
        or math.abs(c.x-move.x) > 20 or math.abs(c.y-move.y) > 45 then return end
    return true
end

function M.submit(state, env, move)
    local c, id = env.character, move.motion_skill
    if not move.motion_ready or env.facing() ~= move.direction or not M.ready(state, env, move) then return end
    if id == flash and (c.y >= move.floor_y or c.y < move.floor_y-105) then return end
    state.motion_task, state.motion_at = move.task_id, env.real_now
    return env.player.skill(id)
end

return M
