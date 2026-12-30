-- 首关的地形与任务目标在这里解释；费用和历史衰减与普通狩猎共用。
local yield = require("lib.combat.field_yield")
local M = {}

-- 中绳 x=-437。每行是观测范围、行走边界和起跳高度。3 从 8 下落，5 从 6 下落。
local floors = {
    {left = -870, right = -468, y = -218, dy = 54, from = -863, to = -473, jump = -278},
    {left = -375, right = -135, y = -346, dy = 56, from = -369, to = -139, jump = -432},
    {left = -50, right = 332, y = -357, dy = 58, from = -42, to = 328, via = 8},
    {left = -1030, right = -521, y = -488, dy = 72, from = -1025, to = -526, jump = -808},
    {left = -882, right = -642, y = -674, dy = 48, from = -877, to = -647, via = 6},
    {left = -1015, right = -446, y = -937, dy = 74, from = -1010, to = -451, jump = -1050},
    {left = -832, right = -452, y = -1148, dy = 58, from = -827, to = -457, jump = -1270},
    {left = -340, right = 236, y = -572, dy = 81, from = -335, to = 231, jump = -840},
    -- 从 -1240 离绳到台面时 x 约 -300，仍在左沿外。绳顶 -1471，多爬 210 可多横移约 51。
    {left = -277, right = -61, y = -898, dy = 42, from = -272, to = -66, jump = -1450},
}
M.floors = floors

-- 原生挂绳先于横坐标归中。沿用通用移动的附着容差；本图最近的其他绳轴相距 100 像素。
function M.on_middle(c)
    return c.on_rope and math.abs(c.x + 437) <= 10
end

function M.platform(v)
    for i, f in ipairs(floors) do
        if v.x >= f.left and v.x <= f.right and math.abs(v.y - f.y) < f.dy then return i end
    end
end

function M.start(ctx, f, k, drop)
    f.trip = { k = k, start = ctx.tick.time, hp = ctx.game.character.hp, loss = 0, stock = f.stock,
        pickup = drop ~= nil, coupon = drop and drop.object_id }
end

-- 贡献广播可能在离地之后才读到。按实际事件时间计入接战区间，不吃掉下一趟的奖励。
local function observe_reward(ctx, v)
    if not ctx.shared or not v.since then return end
    local fact = ctx.shared.read("agent.kpq.reward")
    local reward, now = fact and fact.value, ctx.tick.time
    if reward and fact.session_id == "resident-map-heat" and fact.scope == "scene"
        and reward.actor == ctx.game.character.id and reward.worker == ctx.tick.script_id
        and reward.scene == ctx.game.world.scene_generation and reward.at >= v.since
        and reward.at <= (v.air or now) and now - reward.at < 0.9 and reward.sequence > (v.sequence or 0) then
        v.awards, v.sequence, v.last = (v.awards or 0) + 1, reward.sequence, now
        v.loss_at_progress = v.loss
    end
end

function M.finish(ctx, f, reason)
    local v, now = f.trip, ctx.tick.time
    f.trip = nil
    if not v then return end
    if v.pickup then
        -- 取券落错台，只记这张券的绕路成本，不把取券当成战斗失败。
        if reason == "miss" and v.coupon then
            f.detours = f.detours or {}
            yield.record(f.detours, v.coupon, now, {travel = now - v.start, fight = 0, recovery = 0, failed = true})
        end
        return
    end
    if v.fallen then reason = "fall" end
    if not v.target and reason ~= "miss" and reason ~= "fall" and reason ~= "retreat" then
        if reason ~= "leave" or not v.landed or not ctx.game.scene.monsters_complete then return end
        -- 到场后确认没有工作可做，只有路程和等待成本，不是打了零伤害。
        reason = "empty"
    end
    local landed = v.landed or now
    local stop = reason == "fall" and v.air or now
    v.travel, v.fight, v.recovery = landed - v.start, stop - landed, now - stop
    v.lost, v.failed = reason == "fall", reason == "miss" or reason == "retreat" or reason == "empty"
    if v.lost then f.recovery = v.recovery end
    -- 同一份工作可能既看到血条变化又收到奖励，不相加。
    observe_reward(ctx, v)
    if v.awards then v.progress = math.max(v.awards, v.progress or 0) end
    yield.record(f.book, v.k, now, v)
    -- 首关都是同种目标。用本人的接战节奏给所有台估时，未到过的台没有速度特权。
    if v.progress and v.progress > 0 then
        f.fight = (f.fight or 0) + v.fight
        f.progress = (f.progress or 0) + v.progress
    end
    -- 就地接战没有走这条绳路。未知战果不当零伤害，没到、掉台和撤退的时间仍已付出。
    if v.travel > 0 and (v.progress or v.lost or v.failed) then
        f.routes = f.routes or {}
        local row = f.routes[v.k] or {paid = 0, progress = 0}
        row.paid = row.paid + now - v.start
        row.progress = row.progress + (v.progress or 0)
        f.routes[v.k] = row
    end
    local spent = v.stock and f.stock and math.max(0, v.stock - f.stock)
    ctx.game.log(("废都结算 台%d %s 去%.1f 战%.1f 恢复%.1f 损血%d 药食%s 进展%s"):format(
        v.k, reason, v.travel, v.fight, v.recovery, v.loss, spent or "?", v.progress and ("%.2f"):format(v.progress) or "?"))
end

-- 只跟踪同一只鳄鱼连续有效的血条变化。出手次数、缓存不变和对象消失均不是命中或击杀。
-- 同一队友连续在场且本人没在打时，用最近两次实际掉血间隔估算剩余时间。
local function observe_mobs(ctx, f, q)
    local g, now = ctx.game, ctx.tick.time
    local peers, seen = {}, {}
    if q.all then
        for _, id in ipairs(q.members) do
            local k = id ~= g.character.id and M.platform(q.players[id])
            if k then peers[k] = id end
        end
    end
    if g.scene.monsters_complete then
        for _, mob in ipairs(g.scene.monsters) do
            if mob.template_id == 9300001 and mob.hp_source == "server_mob_hp" and mob.hp_sequence then
                local id, k = mob.object_id, M.platform(mob)
                local old = f.seen[id]
                local row = { k = k, peer = peers[k], hp = mob.hp_percent, seq = mob.hp_sequence }
                seen[id] = row
                if old and old.k == k and row.seq >= old.seq then
                    local change = row.seq > old.seq and row.hp < old.hp
                    local v = f.trip
                    if v and v.target == id and v.target_floor == k then
                        -- 离地时暂存，只有回到同台才采纳；回绳路上队友的战果不抵扣本次失台。
                        if change then v.pending = (v.pending or 0) + (old.hp - row.hp) / 100 end
                    elseif row.peer and row.peer == old.peer then
                        if change then
                            row.hit = now
                            if old.hit and now - old.hit < 2 then
                                row.finish = now + row.hp * (now - old.hit) / (old.hp - row.hp)
                            end
                        else
                            row.hit, row.finish = old.hit, old.finish
                        end
                    end
                end
            end
        end
    end
    f.seen, f.at = seen, now
    if f.trip then observe_reward(ctx, f.trip) end
end

local function deferred(f, drop, now)
    local row = f.detours and f.detours[drop.object_id]
    return row and now < row.retry
end

-- 绳上和借道途中共用。换成同台另一张券时，后续空跑只记在当前对象上。
local function continue_pickup(ctx, f, v)
    if not f.coupons or not M.can_collect(ctx, f, v.k) then return false end
    local scene, now = ctx.game.scene, ctx.tick.time
    if not scene.drops_complete or scene.players_complete == false then return true end
    for _, drop in ipairs(scene.drops) do
        if not drop.item_id and not drop.money then return true end
    end
    for _, drop in ipairs(f.coupons) do
        if M.platform(drop) == v.k and not deferred(f, drop, now) then
            v.coupon = drop.object_id
            return true
        end
    end
    return false
end

function M.observe(ctx, s, q, coupons)
    local g, now = ctx.game, ctx.tick.time
    local c = g.character
    local f = s.fields
    if not f then
        f = {book = {}, seen = {}}
        s.fields = f
    end
    local here = c.on_ground and M.platform(c)
    f.stock, f.coupons = q.potions, coupons
    if ctx.tick.overrun or f.at and now - f.at > 2 then
        f.seen = {}
        -- 战斗证据断开，但仍在中绳上时不能重置已付去程与等落点的起点。
        if not (M.on_middle(c) and f.trip and f.trip.route) then f.trip = nil end
    end
    if not f.at or now - f.at >= 0.2 then observe_mobs(ctx, f, q) end
    local v = f.trip
    if v then
        local loss = math.max(0, v.hp - c.hp)
        v.hp, v.loss, v.burst = c.hp, v.loss + loss, math.max(v.burst or 0, loss)
        if v.landed then
            if here == v.k and not v.fallen then
                v.air = nil
                if v.pending then
                    v.progress = (v.progress or 0) + v.pending
                    v.last, v.loss_at_progress, v.pending = now, v.loss, nil
                end
            else
                v.air = v.air or now
                -- 借道不可接战的落脚点仍在恢复。到能选台的中绳或接手新目标才结算。
                if here then v.fallen = true end
                if M.on_middle(c) and c.y <= -232 then M.finish(ctx, f, "fall") end
            end
        elseif here == v.k then
            v.landed = now
            if v.launch then
                f.entries = f.entries or {}
                f.entries[here] = {x = c.x, flight = now - v.launch}
            end
        elseif here and here ~= floors[v.k].via or c.on_rope and not v.route then
            M.finish(ctx, f, "miss")
        elseif here and v.pickup and not continue_pickup(ctx, f, v) then
            M.finish(ctx, f, "pickup")
        end
    end
    if here and f.leave ~= here or c.on_rope then f.leave = nil end
    return f, here
end

local function reserve(c)
    -- 与通用战斗的生命下限一致。恢复交给主控，不能先假设下一瓶药生效。
    return c.max_hp and c.hp - c.max_hp * 0.3 or 0
end

local function safety(ctx, f, k)
    local available = reserve(ctx.game.character)
    if available <= 0 then return true, 0 end
    return yield.safety(f.book, k, ctx.tick.time, available)
end

function M.can_collect(ctx, f, k, drop)
    return not safety(ctx, f, k) and not (drop and deferred(f, drop, ctx.tick.time))
end

-- 只有本人从中绳直接跳到过的台，才有可供参考的落点和飞行时间。选怪框只提示拥挤。
function M.depart(ctx, f)
    local v, now = f.trip, ctx.tick.time
    local k, scene = v.k, ctx.game.scene
    local direct = v.route == k and not v.pickup
    local entry = direct and f.entries and f.entries[k]
    if entry and f.recovery and scene.monsters_complete and now - (v.wait or now) < f.recovery then
        for _, mob in ipairs(scene.monsters) do
            local r = mob.attack_rect
            if r and mob.active ~= false and mob.template_id == 9300001 and M.platform(mob) == k then
                local dx = (mob.velocity and mob.velocity.x or 0) * entry.flight
                if r.left + math.min(0, dx) <= entry.x and r.right + math.max(0, dx) >= entry.x then
                    v.wait = v.wait or now
                    return false
                end
            end
        end
    end
    if v.wait then ctx.game.log(("废都等落点 台%d 等%.1f"):format(k, now - v.wait)) end
    if direct then v.launch = now end
    v.route = nil
    return true
end

local function travel_time(y, floor)
    local jump = floor.via and floors[floor.via].jump or floor.jump
    return 1 + math.abs(y - jump) / 100 + (floor.via and 2 or 0)
end

-- 撤离时也用绳上的选择顺序。已让出的近台不能用来压低试探另一处的时间预算。
local function compare(ctx, f, need, exclude)
    local scene, now = ctx.game.scene, ctx.tick.time
    local count, covered, drops = {}, {}, {}
    local c = ctx.game.character
    local y = c.on_rope and c.y or -232
    for _, mob in ipairs(scene.monsters or {}) do
        local k = M.platform(mob)
        if k and k ~= exclude and mob.template_id == 9300001 and mob.active ~= false then
            count[k] = (count[k] or 0) + 1
            local row = f.seen[mob.object_id]
            if row and row.k == k and row.finish and now - row.hit < 2 and row.finish > now
                and row.finish <= now + travel_time(y, floors[k]) then
                covered[k] = (covered[k] or 0) + 1
            end
        end
    end
    if need then
        for _, drop in ipairs(f.coupons or {}) do
            local k = M.platform(drop)
            if k and drop.item_id == 4001007 and drop.landed and not deferred(f, drop, now) then drops[k] = drop end
        end
    end
    local best, rate, pickup, skip = nil, 0, nil, {}
    local pace = f.progress and f.fight / math.max(1, f.progress) or 0
    for k, floor in ipairs(floors) do
        local work = (count[k] or 0) - (covered[k] or 0)
        local unsafe, delay = safety(ctx, f, k)
        if unsafe then
            skip[#skip+1] = k .. "危险"
        elseif drops[k] then
            if not pickup or floor.y > floors[pickup].y then pickup = k end
        elseif delay > 0 then
            skip[#skip+1] = ("%d暂让%.1fs"):format(k, delay)
        elseif covered[k] and work == 0 then
            skip[#skip+1] = k .. "队友推进"
        elseif work > 0 then
            -- 把下一份工作的初估与同一路线的真实成果按总时间合算，不提前兑现整台存量。
            local travel = travel_time(y, floor)
            local row = f.routes and f.routes[k]
            local score = (1 + (row and row.progress or 0)) / (travel + pace + (row and row.paid or 0))
            if score > rate then best, rate = k, score end
        end
    end
    return {best = best, rate = rate, pickup = pickup, coupon = drops[pickup],
        count = count, covered = covered, skip = skip}
end

local patrol = {8, 6, 4}

function M.route(ctx, f, q, need)
    local c, now = ctx.game.character, ctx.tick.time
    local v, scene = f.trip, ctx.game.scene
    if v and v.route then
        if v.pickup then
            if continue_pickup(ctx, f, v) then return v.route end
        elseif not (need and v.wait and scene.drops and scene.drops[1]) then
            return v.route
        end
    end
    if f.recheck and now < f.recheck then return end
    local inv = ctx.game.inventory
    if inv.status == "ok" and inv.checksums_valid and inv.equipped then
        local weapon = 0
        for _, item in ipairs(inv.equipped) do
            if item.slot == -11 then weapon = item.item_id end
        end
        if f.weapon and (f.weapon ~= weapon or f.level ~= c.level) then
            f.book, f.routes, f.fight, f.progress = {}, nil, nil, nil
        end
        f.weapon, f.level = weapon, c.level
    end
    local result = compare(ctx, f, need)
    local best, pickup = result.best, result.pickup
    if v and v.route then
        -- 原台券已消失，或等落点时有券可捡。改选时可能要降回更低的起跳处。
        if not v.pickup and not pickup then return v.route end
        M.finish(ctx, f, "pickup")
        f.descend = true
    end
    -- 尚无活怪读数时分散探路。巡台不再定期覆盖实战结果。
    if not best and not pickup and not next(result.count) and not next(f.book) and reserve(c) > 0 then
        best = 7
        for i, id in ipairs(q.crew) do if id == c.id then best = patrol[i] end end
    end
    local k = pickup or best
    f.recheck = not k and now + 0.5 or nil
    if k or not f.waiting then
        ctx.game.log(("废都选台 %s 台%d 怪%d 已覆盖%d 估计%.3f/s %s"):format(
            pickup and "取券" or best and "接战" or "等待", k or 0, result.count[k] or 0, result.covered[k] or 0,
            pickup and 0 or result.rate, table.concat(result.skip, ",")))
    end
    f.waiting = not k
    if k then
        M.start(ctx, f, k, result.coupon)
        f.trip.route = floors[k].via or k
        return f.trip.route
    end
end

function M.engage(ctx, f, k, mob, ready)
    local c, now = ctx.game.character, ctx.tick.time
    local v = f.trip
    if v and not v.fallen and v.k ~= k and (v.pickup or not ready) then return false end
    if not v or v.fallen or not v.last then
        local unsafe, delay = safety(ctx, f, k)
        if unsafe or delay > 0 then return false end
        if not v or v.fallen or v.pickup then
            if v and v.fallen then M.finish(ctx, f, "fall") end
            M.start(ctx, f, k)
            v = f.trip
            v.landed = now
        elseif v.k ~= k then
            -- 还在借道就能打到。保留已付的去程，风险和战果记在实际站台。
            v.k, v.landed = k, now
        end
        v.last = now
    end
    -- 只看上次推进之后的付出。仅仅挥过一次不重置；受击风险和时间成本独立判断。
    local elapsed = now - v.last
    local check = elapsed > 2 + v.landed - v.start
    local stalled = check and v.loss - (v.loss_at_progress or 0) >= reserve(c)
    if check and not stalled and now >= (v.check or 0) then
        v.check = now + 0.5
        -- 给替代战场从进场到完成一次接战的时间；缺样只触发试探，不认定零伤害。
        local other = compare(ctx, f, false, k)
        stalled = elapsed * other.rate > 1 or (M.platform(mob) ~= k and not other.best)
    end
    if reserve(c) <= (v.burst or 0) or stalled then
        M.finish(ctx, f, "retreat")
        return false
    end
    return true
end

-- 移动、转身和等待不切换血条跟踪对象；提交攻击意图也不是命中证明。
function M.aimed(ctx, f, mob)
    local v, target_floor = f.trip, M.platform(mob)
    local row = f.seen[mob.object_id]
    if row and row.hit and ctx.tick.time - row.hit < 2 and v.target ~= mob.object_id then
        ctx.game.log(("废都合击意图 站%d 目标%s 对象%s"):format(v.k, target_floor or "?", mob.object_id))
    end
    if target_floor ~= v.k and v.target ~= mob.object_id then
        ctx.game.log(("废都隔台 站%d 目标%s 对象%s"):format(v.k, target_floor or "?", mob.object_id))
    end
    v.since = v.since or ctx.tick.time
    v.target, v.target_floor = mob.object_id, target_floor
end

return M
