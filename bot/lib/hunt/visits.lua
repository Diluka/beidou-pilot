-- 由 Hunt 的任务持有；不跨请求、场景或打法复用，不依赖可选的采样会话。
local feedback = require("lib.combat.field_yield")
local protocol = require("lib.agent.protocol")
local terrain = require("lib.terrain")
local M = {}

function M.factor(history, platform, travel, work)
    if not history or not history.book[platform] then return 1 end
    local result = feedback.estimate(history.book, platform, history.now, {
        travel = travel, work = work, reserve = history.reserve, seconds = 2,
    })
    if result.unsafe or result.delay > 0 then return nil end
    -- 正向收益已由实收热力决定。每只最多两秒，保留原有窗口剪枝上界。
    return math.min(1, result.factor)
end

function M.finish(s, env, lost, failed)
    local v = s.visit
    s.visit = nil
    if not v or not (v.landed or failed) then return end
    local now = env.now
    local stop = lost and v.air or now
    local sample = {
        travel = (v.landed or now) - v.start, fight = v.landed and stop - v.landed or 0,
        recovery = now - stop, lost = lost or false, failed = failed or false, loss = v.loss, progress = v.progress,
    }
    -- 没到站的行程只记诊断；走不通的窗口和边由原有导航机制避让，不封整台。
    if v.landed and v.platform then feedback.record(s.history.book, v.platform, now, sample) end
    sample.request_id, sample.platform, sample.version = s.order.request_id, v.platform, s.order.version
    env.event("hunt.visit", sample, {level = "normal", ttl_ms = protocol.RESULT_TTL_MS})
end

function M.order(s, env, phase, reason, field)
    if phase == "paused" then s.visit = nil; return end
    if phase == "fight" and field == s.field then return end
    if phase == "fight" and not field.local_area then
        -- 接战交接本身就证明到站，不等转完身或第一次成功出手。改道则不沿用旧去程。
        if not (s.order and s.order.phase == "travel" and reason == "field_selected") then M.finish(s, env) end
        local v = s.visit or {start = env.now, loss = 0}
        v.platform, v.y, v.landed, s.visit = s.history.here, s.history.y, env.now, v
        return
    end
    if phase == "travel" and not field.joint then
        if reason == "field_moved" and s.visit then
            s.visit.platform = field.stance
            return
        end
        M.finish(s, env)
        s.visit = {platform = field.stance, start = env.now, loss = 0}
    else
        M.finish(s, env)
    end
end

function M.observe(s, env, world, here, move, fight, shot, floor)
    local c, h, now = world.character, s.history, env.now
    local alternate = shot.alternate and shot.alternate.skill_id
    if not h or h.weapon ~= shot.weapon_id or h.skill ~= shot.skill_id or h.alternate ~= alternate then
        h = {book = {}, weapon = shot.weapon_id, skill = shot.skill_id, alternate = alternate}
        s.history, s.visit = h, nil
    end
    local from, y, hp, at = h.here, h.y, h.hp, h.now
    h.now, h.hp, h.reserve, h.here, h.y = now, c.hp, c.hp - floor * c.max_hp, here, c.y
    -- 执行体比调度快：出手后马上离地时，最新回执已经变为等待接地。次数只证明尝试过。
    local attacks = fight and fight.attacks
    local attempted = not here and from and attacks and h.attacks and attacks > h.attacks
    h.attacks = attacks
    local v = s.visit
    if v then v.loss = v.loss + math.max(0, hp - c.hp) end
    if not s.order or s.order.phase ~= "fight" then return end
    local attacking = fight and (fight.phase == "engaged" or attempted) and not fight.route_target_id
    local ready = attacking or fight and fight.phase == "need_facing"
    if ready and (here or from) and not (v and v.landed) then
        -- 附近接战没有到站交接。首次看到转身或出手反馈时，只向前追溯到紧邻的接地拍。
        local start = from and at or now
        v = v or {start = start, loss = from and math.max(0, hp - c.hp) or 0}
        v.platform, v.y, v.landed, s.visit = here or from, y, start, v
    end
    if not v or not v.landed then return end

    -- 只比较当前主攻实例上相邻的有效读数。缓存不变、换怪和消失都不是零推进证据。
    local target = here == v.platform and fight and not fight.route_target_id
        and (attacking or fight.target_id == v.target) and fight.target_id
    local mob
    if target then
        for _, m in ipairs(world.mobs) do
            if m.object_id == target and m.hp_source == "server_mob_hp" and m.hp_sequence and m.hp_percent
                and (not s.types or s.types[m.template_id]) then
                mob = m
                break
            end
        end
    end
    if mob and target == v.target and mob.template_id == v.template and v.sequence
        and mob.hp_sequence > v.sequence and mob.hp_percent < v.percent then
        v.progress = (v.progress or 0) + (v.percent - mob.hp_percent) / 100
    end
    v.target, v.template = target, mob and mob.template_id
    v.sequence, v.percent = mob and mob.hp_sequence, mob and mob.hp_percent

    if not here or here ~= v.platform and not (move and move.can_redirect and fight) then
        -- 已经触地但尚在收尾的动作，仍要等到允许重新选场。
        v.air = v.air or now
    elseif here ~= v.platform then
        -- 只认离台前的意图；落地后战斗反馈可能已在要求爬回原台。
        local lost = not v.moving and c.y > v.y
        M.finish(s, env, lost)
        if lost then s.fallen = true end
    else
        v.air, v.y = nil, c.y
        if fight and (ready or fight.phase == "jump_throw" or fight.phase == "positioning") then
            v.moving = fight.phase == "jump_throw" or fight.phase == "positioning" and fight.x and fight.y
                and terrain.platform_at(s.graph, fight.x, fight.y, s.graph.model.stand_height) ~= here
        end
    end
end

return M
