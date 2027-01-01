-- 第一至三关。巡查点只用来分配楼层、补足视野；出手和拾取只认当前场景的实例。
local field = require("lib.lpq.field")
local travel = require("lib.lpq.travel")
local attack = require("lib.combat.opportunity")
local encounter = require("lib.combat.encounter")
local terrain = require("lib.terrain")
local loot = require("lib.loot")
local pool = require("lib.agent.goal_pool")
local M = {}

local first, main, room, third = 922010100, 922010200, 922010201, 922010300
-- x、脚点 y、该带应看到终态的普通箱数。相邻巡查点的中线是分界。
local floors = {
    [first] = {
        { 149, -3016 },
        { 6, -2552 },
        { 90, -1991 },
        { 156, -1728 },
        { -81, -1147 },
        { 120, -713 },
    },
    [main] = {
        { 51, -177, 2 },
        { -63, -489, 1 },
        { 158, -770, 3 },
        { -70, -1108, 2 },
        { 155, -1661, 2 },
        { 138, -2354, 1 },
    },
    [room] = { { 142, -804, 1 }, { -133, -1460, 1 }, { 132, -2209, 1 }, { 149, -3113, 1 } },
    [third] = {
        { -116, -2428, 1 },
        { -205, -2157, 1 },
        { 171, -1879, 1 },
        { 151, -1247, 2 },
        { 163, -640, 1 },
        { 0, -160, 2 },
    },
}

function M.band(map, y)
    local best, distance
    for i, point in ipairs(floors[map]) do
        local dy = math.abs(point[2] - y)
        if not distance or dy < distance then
            best, distance = i, dy
        end
    end
    return best
end

function M.route(map, slot, count)
    -- 陷阱只卷走当时在主图的人。房内第一人顺着出口方向逐层复核，独自被卷走也能收全。
    if map == room then
        if slot == 1 then return { 1, 2, 3, 4 } end
        if slot <= 4 then return { 6 - slot } end
        return {}
    end
    -- 相邻楼层成段分配，从入口往外扫。一、二关把多出来的任务分给近端，三关从中层向两端走。
    local route = {}
    for i = 1, #floors[map] do
        local offset = map == third and (i - 1) * count or i * count - 1
        if offset // #floors[map] + 1 == slot then
            if map == third and i > 3 then
                route[#route + 1] = i
            else
                table.insert(route, 1, i)
            end
        end
    end
    return route
end

-- 三种箱都链接 2202002，第四击进入终态。失去视野不是击破，重复的消失广播也只算一次。
function M.observe(map, opened, events)
    local trap, boxes, totals = nil, {}, {}
    local template = map == third and 2201001 or 2202003
    for _, list in ipairs({ events.reactors or {}, events.reactor_departures or {} }) do
        for _, r in ipairs(list) do
            if r.template_id == 2200002 and map == main then
                if r.state == 4 or list == events.reactors then trap = r end
            elseif r.template_id == template then
                if r.state == 4 then
                    opened[r.object_id] = M.band(map, r.y)
                elseif list == events.reactors then
                    boxes[#boxes + 1] = r
                end
            end
        end
    end
    for _, band in pairs(opened) do
        totals[band] = (totals[band] or 0) + 1
    end
    local missing = {}
    for i, point in ipairs(floors[map]) do
        missing[i] = (totals[i] or 0) < (point[3] or 0)
    end
    return trap, boxes, missing
end

local function distance(c, obj) return math.abs(c.x - obj.x) + 2 * math.abs(c.y - obj.y) end

-- 没有手头任务时按现场距离补漏，等距依名册顺序；自己的楼层有迟到的掉落时不受邻近范围限制。
function M.helper(workers, players, obj) return loot.collector(workers, players, obj, 2) end

function M.step(ctx, s, q)
    local c, scene, p = ctx.game.character, ctx.game.scene, ctx.game.player
    local map, now = q.map, ctx.tick.time
    if map == room then s.trapped = true end
    if s.scene ~= q.scene then
        s.scene, s.field, s.travel, s.opened = q.scene, {}, {}, {}
        s.goals = pool.new()
        s.route, s.empty, s.target, s.leaving = nil, nil, nil, nil
    end
    local function action(_, reason)
        if reason then
            p.stop("owned")
            return "failed", reason
        end
    end
    if map == room and (q.collect_done or q.total >= q.target or s.leaving) then
        if not s.leaving then
            s.leaving = true
            p.stop("owned")
        end
        q.phase = "trap_exit"
        return action(travel.portal(ctx, s.travel, -157, -3887))
    end
    local trap, boxes, missing = M.observe(map, s.opened, scene.party_events)
    if map == main and not s.trapped then
        -- 先开陷阱，避免主图刚掉票就被全图传走。迟到者没有副图履历，以现场终态为准。
        if trap and trap.state == 4 then
            s.trapped = true
        else
            q.phase = "trigger_trap"
            if c.id ~= q.workers[1] then
                p.stop("owned")
                return
            end
            if trap then
                s.target = trap.object_id
                return action(field.box(ctx, s.field, q, trap))
            end
            if s.target then
                s.target, s.field = nil, {}
                p.stop("owned")
            end
            local arrived, reason = travel.to(ctx, s.travel, 168, -2123)
            if arrived then q.phase = "waiting_trap_reactor" end
            return action(nil, reason)
        end
    end
    if not s.route then
        if map == room and not scene.players_complete then
            p.stop("owned")
            return
        end
        local slot = 0
        for _, id in ipairs(q.workers) do
            if map ~= room or q.players[id] then slot = slot + 1 end
            if id == c.id then break end
        end
        s.route = M.route(map, slot, #q.workers)
        s.own = {}
        for _, i in ipairs(s.route) do
            s.own[i] = true
        end
    end
    local band = s.route[1]
    local point = floors[map][band]
    -- 先清本段。空闲后只帮离自己最近、没有更近队友的现场目标，不追着队友全塔折返。
    local function assigned(obj)
        local i = M.band(map, obj.y)
        if band then return i == band end
        if s.own[i] then return true end
        -- 怪物和箱子只协助邻层。票会消失，原负责人若已跌到塔底，允许最近的空闲队员接手。
        return map ~= room
            and (obj.item_id == q.item or math.abs(c.y - obj.y) <= 500)
            and M.helper(q.workers, q.players, obj) == c.id
    end
    local drop = field.loot(ctx, q, s.field, assigned)
    local target, best, fight, outside
    local ids = {}
    local function consider(obj, monster)
        if obj.object_id ~= s.target and not assigned(obj) then return end
        if monster then ids[#ids + 1] = obj.object_id end
        local cost = obj.object_id == s.target and -1 or distance(c, obj)
        if not best or cost < best then
            target, best, fight = obj, cost, monster
        end
    end
    local nearby = {}
    if q.card.mobs then
        for _, mob in ipairs(scene.monsters or {}) do
            local id = mob.template_id
            if mob.active ~= false and mob.hp_percent ~= 0 and mob.x and mob.y and q.card.mobs[id] then
                if q.card.wall and math.abs(mob.x) + 25 >= q.card.wall then
                    if assigned(mob) then outside = true end
                else
                    consider(mob, true)
                    if math.abs(c.y - mob.y) <= 150 then
                        nearby[#nearby + 1] = { mob = mob, distance = distance(c, mob) }
                    end
                end
            end
        end
    end
    for _, box in ipairs(boxes) do
        consider(box, false)
    end
    -- 远处有票时也要清路，否则上层怪能在每次起跳时把人撞回绳底。
    -- 已到脚边的票优先捡，跨台动作途中不抢键，其他分区的怪只从当前站位打。
    local close = drop and math.abs(c.y - drop.y) < 30 and math.abs(c.x - drop.x) < 65
    local busy = travel.busy(s.field.travel or s.travel)
    -- 本层清场与收票共享行程，挡路时先清怪。原地清路的出手机会不改变分工和行程目标。
    local guarding = drop
        and fight
        and math.abs(target.y - c.y) <= 150
        and (target.y - c.y) * (target.y - drop.y) <= 0
        and distance(c, target) < distance(c, drop)
    if busy then guarding = fight and s.field.action == "fight" end
    pool.update(s.goals, "take_pass", drop, pool.URGENT, not close and guarding and "guarded")
    pool.update(s.goals, "clear_floor", target, pool.NORMAL)
    if not close and nearby[1] and c.on_ground and not c.on_rope and not busy then
        local nav = ctx.scene.terrain.navigation
        local index = nav and terrain.platform_at(nav, c.x, c.y, 5)
        if index then
            local floor = nav.platforms[index]
            local shot = attack.ready(ctx, nearby, { from = floor.left, to = floor.right }, 8)
            if shot then
                q.phase, s.empty = "fight", nil
                p.pickup(false)
                p.jump(false)
                p.skill(nil)
                return action(encounter.target(ctx, q, shot.mob, true))
            end
        end
    end
    local goal = pool.first(s.goals)
    if goal and goal.id == "take_pass" then
        s.empty, s.target, q.phase = nil, drop.object_id, "take_pass"
        return action(field.take(ctx, s.field, q, drop))
    elseif goal then
        s.empty, s.target, q.phase = nil, target.object_id, fight and "fight" or "break_box"
        if fight then return action(field.fight(ctx, s.field, q, target, ids)) end
        return action(field.box(ctx, s.field, q, target))
    end
    if s.target then
        s.target, s.field = nil, {}
        p.stop("owned")
        return
    end
    if outside then
        s.empty, q.phase = nil, "wait_drop_position"
        -- 被撞到墙边时向台内让开，引怪回到可拾取范围。只在本台留有空间时退让。
        if c.on_ground and not c.on_rope and math.abs(c.x) + 25 >= q.card.wall then
            local nav = ctx.scene.terrain.navigation
            local id = nav and terrain.platform_at(nav, c.x, c.y, 5)
            local x = c.x < 0 and 60 - q.card.wall or q.card.wall - 60
            if id and nav.platforms[id].left < x and nav.platforms[id].right > x then
                return action(travel.to(ctx, s.travel, x, c.y))
            end
        end
        p.stop("owned")
        return
    end
    if point and (not c.on_ground or math.abs(c.y - point[2]) > 300) then
        s.empty, q.phase = nil, "search_floor"
        return action(travel.to(ctx, s.travel, point[1], point[2]))
    end
    p.stop("owned")
    q.phase = missing[band] and "waiting_reactors_" .. band or "check_floor"
    local complete = scene.drops_complete and (q.level == 2 or scene.monsters_complete) and not missing[band]
    for _, item in ipairs(scene.drops or {}) do
        if
            (item.item_id == q.item or not item.item_id and not item.money)
            and (not item.x or not item.y or assigned(item))
        then
            complete = false
        end
    end
    -- 打破箱子与出怪、击杀与掉落并非同拍，留一秒给生成和落地；只确认本段，绝不推算票数。
    if not complete then
        s.empty = nil
        return
    end
    s.empty = s.empty or now
    if now - s.empty < 1 then return end
    if band then
        table.remove(s.route, 1)
        s.empty = nil
    elseif map == room then
        s.leaving = true
    else
        if q.bot_leader and q.total < q.target then q.phase = "wait_missing_pass" end
        return "ready"
    end
end

return M
