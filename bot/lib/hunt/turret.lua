-- 只在本轮自由狩猎内学习。指挥预测机会，不发输入，也不拿虚拟站位查原版射线。
local range = require("lib.hunt_range")
local fields = require("lib.hunt.fields")
local combat = require("lib.hunt.combat")
local terrain = require("lib.terrain")
local refuge = require("lib.refuge")
local space = require("lib.combat.space")
local M = {}

local STOP = 12 -- 与行走控制器的落点容差一致。

-- 长台按武器射程分段，短台保留中点。只生成有刹停余量的脚点，不依赖地图编号或平台顺序。
local function sites(graph, spawns, reach)
    local points = {}
    local risk = refuge.ranged_risk(graph, spawns, {})
    for i, p in ipairs(graph.platforms) do
        local width = p.right - p.left
        if width > 2 * STOP then
            local n = math.ceil(width / (reach / 2))
            for j = 1, n do
                local x = math.floor(p.left + width * (j - 0.5) / n)
                local y = refuge.height_at(p, x)
                if terrain.platform_at(graph, x, y, graph.model.stand_height) == i then
                    points[#points + 1] = {platform = i, x = x, y = y, risk = risk and risk[i], samples = 0, clear = 0}
                end
            end
        end
    end
    return points
end

-- 只算能投射的候选。原版可能在同向目标间替选，近战干扰始终检查完整场景。
local function coverage(point, probe, world, targets, seen)
    local n, ground, contact = 0, 0, false
    for _, mob in ipairs(world.mobs) do
        local r = mob.attack_rect
        if mob.active ~= false and r and r.left < point.x + probe.near and r.right > point.x - probe.near
            and r.top < point.y and r.bottom > point.y - probe.height then contact = true; break end
    end
    for _, mob in ipairs(targets) do
        local side = mob.x < point.x and "left" or "right"
        local _, why = range.evaluate(probe, point, mob, side, nil, world)
        if why == "projectile_stance_unknown" or why == "terrain_clearance_unknown" then
            n = n + 1
            if seen then seen[mob.object_id] = true end
            if mob.can_fly ~= true then ground = ground + 1 end
        elseif why == "projectile_melee_fallback_possible" then
            contact = true
        end
    end
    return n, contact, ground
end

local function candidates(s, world)
    local targets = {}
    for _, mob in ipairs(world.mobs) do
        local id = mob.object_id
        if id and id > 0 and mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0)
            and mob.x and mob.y and mob.attack_rect and (not s.types or s.types[mob.template_id]) then
            if not s.skipped[id] then targets[#targets + 1] = mob end
        end
    end
    return targets
end

-- 只学习本阵地射程内的新机会，不把远处刷新、短暂遮挡后的同一只怪当成下一波。
local function arrivals(post, seen, now, scan)
    for id in pairs(seen) do
        if not post.seen[id] and not (post.previous and post.previous[id]) then
            if post.wave and now - post.wave > 2 * scan then
                local gap = now - post.wave
                post.period = post.period and (post.period + gap) / 2 or gap
            end
            post.wave = now
            break
        end
    end
    post.previous, post.seen = post.seen, seen
end

-- 本人出手环不依赖 metrics。进站前的攻击、未解析、普攻和全 MISS 不能续期。
local function feedback(t, source, now, scan)
    local post = t.post
    if t.seq >= source.first_seq - 1 and t.seq < source.last_seq then
        for i = t.seq - source.first_seq + 2, #source.events do
            local event = source.events[i]
            if event.skill_id == t.skill and event.parsed then
                local hit = combat.attack(event)
                if hit.result == "effective" then
                    t.search, t.adjust_after, t.rest = nil, nil, nil
                end
                if post and hit.result == "effective" then
                    if post.shot_at then
                        local gap = (event.at_ms - post.shot_at) / 1000
                        if gap > 0 and gap <= 3 * scan then t.cadence = math.max(scan, math.min(t.cadence or gap, gap)) end
                    end
                    post.shot_at, post.last, post.hits = event.at_ms, now, post.hits + 1
                    post.damage = post.damage + hit.damage
                end
            end
        end
    end
    t.seq = source.last_seq
end

local function report(env, t, reason, order)
    local p = t.post
    env.event("hunt.turret", {request_id = order.request_id, version = order.version,
        reason = reason, platform = p.platform, x = p.x, y = p.y, wait = p.wait,
        hits = p.hits, damage = p.damage, loss = p.loss, seconds = env.now - p.start, period = p.period})
end

-- 原地没有机会时，优先找一步内不穿怪、不换层的落点。另一个目标也能解除封锁。
local function adjust(s, here, probe, world, targets, stride)
    local c, p, best = world.character, s.graph.platforms[here]
    for _, mob in ipairs(targets) do
        if not mob.can_fly and math.abs(mob.x - c.x) <= probe.effects[1].geometry.far_x + stride then
            local room = space.room(world, p, probe, mob, c.x)
            local point = range.approach(probe, c, mob, p, world, nil, stride, function(x, y, margin)
                return (mob.x - c.x) * (mob.x - x) >= 0 and (not room or room(x,y,margin))
            end)
            if point then
                stride, best = math.abs(point.x - c.x), point
                best.platform = here
            end
        end
    end
    return best
end

-- 轮转取样限制每拍工作量。比较持续可射比例、覆盖、刷点暴露及实际路线代价，
-- 不为一瞬间经过的怪或者天上的单个目标换层。
local function survey(t, world, probe, targets)
    for _ = 1, math.min(12, #t.points) do
        t.cursor = t.cursor % #t.points + 1
        local point = t.points[t.cursor]
        local _, contact, count = coverage(point, probe, world, targets)
        local open = count > 0 and not contact
        point.samples = point.samples * 0.875 + 1
        point.clear = point.clear * 0.875 + (open and 1 or 0)
        point.count = open and count or 0
    end
end

-- 比较所有近期观察到的阵地，而不是恰好在这一拍轮到的那一组。出发前按最新受击框复算。
local function seek(t, s, world, options, probe, targets, now, escape)
    local best, score, arrivals
    local horizon = escape and now - escape.since or t.reach / options.speed
    for _, point in ipairs(t.points) do
        if (not escape or point.platform ~= escape.platform)
            and point.clear > 1 and point.clear * 2 >= point.samples and point.count > 0
            and (not point.retry or point.retry <= now) then
            arrivals = arrivals or fields.routes(s.graph, world.character, options)
            local eta
            for _, landing in ipairs(arrivals[point.platform] or {}) do
                local time = landing.eta + math.abs(landing.x - point.x) / options.speed
                eta = math.min(eta or time, time)
            end
            if eta and eta * options.speed > STOP and eta <= horizon then
                local value = point.clear / point.samples * point.count / (point.count + 1) * (point.yield or 1)
                    / ((point.risk or 3) * (1 + eta / horizon))
                if not score or value > score then
                    local _, contact, count = coverage(point, probe, world, targets)
                    if not contact and count > 0 then point.eta, best, score = eta, point, value end
                end
            end
        end
    end
    return best
end

local function order(t, p, count)
    return {turret = t.skill, weapon = t.weapon, platform = p.platform, x = p.x, y = p.y, count = count,
        eta = p.eta, left = p.x - t.reach, right = p.x + t.reach, top = p.y - t.reach, bottom = p.y + t.reach}
end

function M.step(s, env, world, shot, here, move, fight, options, scan)
    local c, now = world.character, env.now
    local active = s.order and s.order.turret
    if s.order and (not move or not fight or not move.can_redirect and move.phase ~= "blocked") then
        return active and "keep" or nil
    end
    local g, t = shot.effects[1].geometry, s.turret
    if t and (t.weapon ~= shot.weapon_id or t.skill ~= shot.skill_id or t.reach ~= g.far_x) then t = nil end
    if t and now < t.next and not (active and move.phase == "blocked") then return active and "keep" or nil end
    local source = env.context and env.context.game.local_attacks
    if not source or source.status ~= "ok" or source.character_id ~= c.id or source.map_id ~= world.map_id
        or source.scene_generation ~= world.scene_generation or not options.speed or #world.mobs > 64
        or #s.graph.platforms > 256 then
        s.turret = nil
        return
    end
    if not t then
        t = {weapon = shot.weapon_id, skill = shot.skill_id, reach = g.far_x, seq = source.last_seq, cursor = 0,
            points = sites(s.graph, env.scene().terrain.monster_spawns, g.far_x)}
        s.turret = t
    end
    t.next = now + scan
    local targets, seen = candidates(s, world), {}
    local probe = {effects = shot.effects, free_aim = true, scan_cache = {left = {}, right = {}},
        height = s.graph.model.stand_height, near = 0}
    for _, box in ipairs(g.melee_guard) do probe.near = math.max(probe.near, box[3]) end
    -- 两种起射点之间的近怪也需要拉开，不能只在已经触发挥击时才退让。
    for _, x in ipairs(g.near_candidates) do probe.near = math.max(probe.near, x) end
    local n, contact = coverage(c, probe, world, targets, seen)
    local beat = t.cadence or 2 * scan
    local stride = math.min(t.reach / 2, options.speed * beat)
    local post = t.post
    feedback(t, source, now, scan)
    survey(t, world, probe, targets)
    local mobile = t.avoid and here == t.avoid.platform and math.abs(c.x - t.avoid.x) <= STOP and now < t.avoid.retry
    -- 连续短移同样消耗一次找位预算；不能靠改目标、挥击或换指令把成本清零。
    local crossing = t.reach / options.speed
    if t.search and now - t.search > crossing + beat and not t.escape then
        t.search, t.rest = nil, now + crossing
    end
    if t.destination then
        local dest = t.destination
        local _, unsafe, count = coverage(dest, probe, world, targets)
        local missed = unsafe or count == 0
        if move.phase == "blocked" or now > t.deadline or (missed and t.missed) or t.rest and now < t.rest then
            dest.retry = now + dest.eta + 2 * beat
            if dest.adjust then t.adjust_after = now + beat end
        elseif (n == 0 or mobile or t.escape and here == t.escape and contact) and move.phase ~= "arrived"
            and (here ~= dest.platform or math.abs(c.x - dest.x) > STOP) then
            t.missed = missed
            return "keep"
        end
        t.destination, t.missed, t.escape = nil, nil, nil
    end
    if t.pressure and t.pressure.platform ~= here then t.pressure = nil end
    if post then
        s.order.count = n
        arrivals(post, seen, now, scan)
        post.loss = post.loss + math.max(0, post.hp - c.hp)
        post.hp = c.hp
        local reason
        if here ~= post.platform or math.abs(c.x - post.x) > stride then
            reason = "displaced"
        elseif post.loss * beat >= s.history.reserve * (now - post.start) or contact and post.loss > 0 and n == 0 then
            reason = "exposed"
        elseif fight.phase == "area_empty" and fight.reason == "terrain_blocked" then
            reason = "terrain_blocked"
        elseif n > 0 then
            if post.empty then
                post.waited = post.waited + now - post.empty
                post.empty, post.wait, post.resumed = nil, nil, now
            end
            if now - math.max(post.last or post.start, post.resumed or post.start) < 3 * beat then
                if post.hits > 0 then s.order.reason = "turret_hold" end
                return "keep"
            end
            reason = "no_hits"
        elseif contact or fight.phase == "blocked" or fight.reason and fight.reason ~= "turret_empty" and fight.phase == "area_empty" then
            reason = "obstructed"
        else
            -- 用本轮实射赚到的时间等回补。没有本人的有效投射，不能仅凭安全或队伍经验站桩。
            if not post.empty then
                post.empty, post.shot_at = now, nil
                local wave = post.period and post.wave + post.period - now or 0
                -- 恢复开火只扣实际等过的时间。安全且连续命中的点，至少与走出射程的时间比较。
                local patience = post.loss == 0 and crossing or beat
                post.wait = math.max(0, math.min(post.hits * beat - post.waited, math.max(wave + scan, patience)))
                if post.wait > 0 then
                    s.order.reason = "turret_wait"
                    report(env, t, "waiting", s.order)
                end
            end
            if now - post.empty < post.wait then return "keep" end
            reason = "depleted"
        end
        report(env, t, reason, s.order)
        -- 偶然一发不能证明身陷近怪的长台值得守。多次被迫解围后，允许用
        -- 已付出的受阻时间换一处别台炮位。重新稳定输出或离台即清除。
        if post.hits * beat >= crossing then
            t.pressure = nil
        elseif reason == "obstructed" or reason == "exposed" then
            local pressure = t.pressure or {platform = here, since = post.start, interruptions = 0}
            pressure.interruptions = pressure.interruptions + 1
            t.pressure = pressure
        end
        -- 只给阵地附近的点记实战成绩；等怪也消耗时间。一次正常射击作冷启动先验。
        for _, point in ipairs(t.points) do
            if point.platform == post.platform and math.abs(point.x - post.x) <= stride then
                point.yield = (post.hits + 1) * beat / (now - post.start + beat) / (1 + post.loss / s.history.reserve)
            end
        end
        if reason == "no_hits" or reason == "exposed" or reason == "terrain_blocked" then
            mobile = true
            t.avoid = {x = c.x, platform = here, retry = now + 3 * beat}
            for _, point in ipairs(t.points) do
                if point.platform == here and math.abs(point.x - c.x) <= stride then point.retry = t.avoid.retry end
            end
        end
        t.post = nil
    end
    if n > 0 and not mobile then
        t.post = {x = c.x, y = c.y, platform = here, hp = c.hp, loss = 0, start = now, hits = 0,
            damage = 0, waited = 0, seen = seen}
        return "fight", "turret_probe", order(t, t.post, n)
    end
    if t.rest and now < t.rest then return end
    local best
    local independent = not s.lease and not s.focus
    if independent and t.pressure and t.pressure.interruptions >= 2 and now - t.pressure.since > crossing then
        best = seek(t, s, world, options, probe, targets, now, t.pressure)
        if best then t.escape, t.pressure = here, nil end
    end
    if not best and not mobile and contact and now >= (t.adjust_after or 0) and not (fight and fight.phase == "jump_throw") then
        local step = adjust(s, here, probe, world, targets, stride)
        if step then
            step.eta, step.adjust = math.abs(c.x - step.x) / options.speed, true
            best = step
        end
    end
    -- 同图队友的错峰、自动建议仍由原选场比较负责。就地射击和同台脱困不需要重新分工。
    if not best and independent then best = seek(t, s, world, options, probe, targets, now) end
    if best then
        t.search = t.search or now
        if best.adjust then t.adjust_after = now + best.eta + beat end
        t.destination, t.deadline = best, now + best.eta + 2 * beat
        return "travel", t.escape and "turret_escape" or best.adjust and "turret_adjust" or "turret_seek", order(t, best)
    end
end

return M
