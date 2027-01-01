-- 第四、五关按报到时的原队分房。房内不共享目标；只有背包增量或全队足额才离开。
local travel = require("lib.lpq.travel")
local field = require("lib.lpq.field")
local special = require("lib.lpq.special")
local M = {}

-- 入口、出口脚点；第四关第三、四室从 out00 出生，仍由 out00 返回。
local doors = {
    [401] = { 69, -1365, -1354, -75 },
    [402] = { -54, -1200, -1362, -75 },
    [403] = { 54, -935, -1366, -75 },
    [404] = { -68, -605, -1366, -75 },
    [405] = { 64, -374, -1362, -75 },
    [501] = { -145, -1291, 193, -259 },
    [502] = { 213, -1079, -147, -3535 },
    [503] = { -205, -966, -147, -3535 },
    [504] = { 213, -855, -147, -3535 },
    [505] = { 84, -524, -147, -3535 },
    [506] = { -123, 252, -147, -3535 },
}

-- 按沿途顺序探查，不能把视野外的箱子算作打完。每个位置只等本箱的一张票。
local crates = {
    [501] = { { -106, -3378 }, { -78, -2350 }, { 101, -2132 }, { -96, -1914 } },
    [502] = { { 208, -1414 }, { -199, -1458 }, { 221, -3009 }, { -204, -3013 } },
    [503] = { { 226, -921 }, { -216, -1493 }, { 227, -2014 }, { 215, -3009 } },
    [504] = { { 148, -1299 }, { -216, -1493 }, { 227, -2014 }, { 215, -3009 } },
    [506] = { { -83, -630 }, { 92, -1064 }, { -81, -1459 }, { -70, -3535 } },
}
crates[505] = crates[503]
local patrol = { { -640, 225 }, { 335, 165 }, { -1380, 285 } }

function M.plan(level, workers, roles, id)
    if not roles.mage then return nil, "room_mage_missing" end
    if level == 4 then
        if not roles.physical then return nil, "room_physical_missing" end
        -- 9300008 物防 470、魔防 70；9300014 相反，第四室有两只。
        if id == roles.mage then return { 401, 402, 403 } end
        if id == roles.physical then return { 404, 405 } end
        return {}
    end
    if not roles.thief then return nil, "room_thief_missing" end
    if id == roles.mage then return { 501 } end
    if id == roles.thief then return { 506 } end
    local ordinary = {}
    for _, other in ipairs(workers) do
        if other ~= roles.mage and other ~= roles.thief then ordinary[#ordinary + 1] = other end
    end
    local plan = {}
    for room = 502, 505 do
        if ordinary[(room - 502) % #ordinary + 1] == id then plan[#plan + 1] = room end
    end
    return plan
end

local function enter(ctx, s, room, door)
    local route = s.route
    if room == 501 and not route.at_gate then
        local arrived, why = special.blink(ctx, route, -1291)
        if not arrived then return nil, why end
        route.at_gate = true
    elseif room == 506 and not route.at_gate then
        s.crossing = true
        -- 下到守门怪之前就核实隐身能否覆盖室内最长一段，避免进房后才发现无法返回。
        local arrived, why = special.cross(ctx, route, -123, 252, 25000)
        if not arrived then return nil, why end
        route.at_gate = true
    end
    return travel.portal(ctx, route.walk, door[1], door[2])
end

local function dark_room(ctx, route, q, room)
    local drop = field.loot(ctx, q, route.field)
    if drop then return field.take(ctx, route.field, q, drop) end
    local template = room <= 403 and 9300008 or 9300014
    for _, mob in ipairs(ctx.game.scene.monsters or {}) do
        if mob.template_id == template and mob.x and mob.y and mob.active ~= false and mob.hp_percent ~= 0 then
            return field.fight(ctx, route.field, q, mob)
        end
    end
    -- 暗室两端相距超过一屏，先向出生区搜索，再巡查实际活动区；怪物消失不代替拾取确认。
    ctx.game.player.skill(nil)
    ctx.game.player.pickup(false)
    if not route.search then route.search = room == 402 and 2 or 1 end
    local point = patrol[route.search]
    local arrived, why = travel.to(ctx, route.walk, point[1], point[2])
    if arrived then route.search = route.search % #patrol + 1 end
    return nil, why
end

function M.crate(room, index, reactors)
    local point = crates[room][index]
    for _, box in ipairs(reactors or {}) do
        if
            box.template_id == 2202003
            and box.state < 4
            and math.abs(box.x - point[1]) <= 10
            and math.abs(box.y - point[2]) <= 10
        then
            return box
        end
    end
end

local function box_room(ctx, route, q, room, index)
    local point = crates[room][index]
    local x, y = point[1], point[2]
    if not route.arrived then
        if room == 501 then
            local arrived, why = special.blink(ctx, route, y)
            if not arrived then return nil, why end
        elseif room == 506 then
            local arrived, why = special.cross(ctx, route, x, y, index == 4 and 25000 or 9000)
            if not arrived then return nil, why end
            if not special.reveal(ctx, route) then return end
        end
        route.arrived = true
    end
    local drop = field.loot(ctx, q, route.field)
    if drop then return field.take(ctx, route.field, q, drop) end
    local box = M.crate(room, index, ctx.game.scene.party_events.reactors)
    if box then return field.box(ctx, route.field, q, box) end
    ctx.game.player.skill(nil)
    ctx.game.player.pickup(false)
    return travel.to(ctx, route.walk, x, y, 28)
end

local function leave(ctx, route, room, door)
    -- 其他队员已证实足额时，506 也不能裸身穿越守卫。未上顶就原路回下门。
    if room == 506 and route.lower then
        if not route.at_gate then
            local arrived, why = special.cross(ctx, route, -216, -221, 25000)
            if not arrived then return nil, why end
            route.at_gate = true
        end
        return travel.portal(ctx, route.walk, -216, -221)
    end
    if room == 501 and route.upper then return travel.portal(ctx, route.walk, 191, -3510) end
    if room == 501 and not route.at_rope then
        local arrived, why = special.blink(ctx, route, -1805)
        if not arrived then return nil, why end
        route.at_rope = true
    end
    return travel.portal(ctx, route.walk, door[3], door[4])
end

function M.progress(room, before, passes)
    if not before then return nil, "room_entry_unconfirmed" end
    local collected = passes - before
    if collected < 0 then return nil, "room_passes_changed" end
    local need = crates[room] and #crates[room] or room == 404 and 2 or 1
    return collected, collected >= need
end

local function step(ctx, s, q)
    local c, p, now = ctx.game.character, ctx.game.player, ctx.tick.time
    if not s.plan then
        local plan, why = M.plan(q.level, q.workers, q.roles, c.id)
        if not plan then return nil, why end
        s.plan, s.index = plan, 1
    end
    local room = s.plan[s.index]
    local main = q.map == 922010000 + q.level * 100
    if not main and q.map ~= 922010000 + (room or 0) then return nil, "room_unexpected_map" end
    if not room then return "ready" end
    local door = doors[room]
    if s.scene ~= q.scene then
        s.scene, s.progress, s.route = q.scene, now, { walk = {}, field = {} }
    end
    if now - s.progress > (room == 506 and 270 or 120) then return nil, "room_progress_timeout" end
    if q.passes == nil then
        p.stop("owned")
        return
    end
    if main then
        if s.leaving then
            if s.crossing then
                q.phase = "room_return_stealth"
                local arrived, why = special.cross(ctx, s.route, 160, -215, 10000)
                if not arrived then return nil, why end
                if not special.reveal(ctx, s.route) then return end
                s.crossing = nil
            end
            s.index, s.leaving, s.before, s.collected = s.index + 1, nil, nil, nil
            s.route, s.progress = { walk = {}, field = {} }, now
            p.stop("owned")
            if not s.plan[s.index] then return "ready" end
            return
        end
        q.phase = "room_enter_" .. room
        s.before = q.passes
        return enter(ctx, s, room, door)
    end
    local collected, complete = M.progress(room, s.before, q.passes)
    if not collected then return nil, complete end
    if s.collected ~= collected then
        s.collected, s.progress, s.route = collected, now, { walk = {}, field = {} }
        p.stop("owned")
    end
    if not s.leaving and (complete or q.collect_done or q.total >= q.target) then
        -- 在长绳中段收到足额报告时先完成当前受保护的攀爬，不能在危险层重新施法。
        if room == 506 and s.route.moving then
            local point = crates[room][collected + 1]
            local arrived, why = special.cross(ctx, s.route, point[1], point[2], 25000)
            if not arrived then return nil, why end
        end
        s.leaving, s.route, s.progress = true, { walk = {} }, now
        s.route.lower = room == 506 and c.y > -3533
        s.route.upper = room == 501 and c.y <= -3508
        p.stop("owned")
    end
    if s.leaving then
        q.phase = "room_exit_" .. room
        return leave(ctx, s.route, room, door)
    end
    q.phase = "room_collect_" .. room
    if q.level == 4 then return dark_room(ctx, s.route, q, room) end
    return box_room(ctx, s.route, q, room, collected + 1)
end

function M.step(ctx, s, q)
    local status, why = step(ctx, s, q)
    if why or status == "ready" then
        ctx.game.player.stop("owned")
        if why then return "failed", why end
        return "ready"
    end
end

return M
