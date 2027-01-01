-- 第五关的位移和隐身。按键受理不是到达或防护证据，分别核对落脚层和本人的 DARKSIGHT。
local travel = require("lib.lpq.travel")
local M = {}
local teleports = { 2101002, 2201002, 2301001, 12101003 }
local stealth = { 4001003, 14001003 }

local function cast(ctx, s, ids)
    local p, c, now = ctx.game.player, ctx.game.character, ctx.tick.time
    if s.cast then
        if now - s.cast >= 0.2 then
            p.skill(nil)
            p.move(nil)
        end
        if now - s.cast > 3 then return nil, "room_skill_unconfirmed" end
        return
    end
    if not c.skills_complete or not c.on_ground or not c.action_idle then return end
    for _, id in ipairs(ids) do
        local skill = c.skills[tostring(id)]
        if skill and skill.level > 0 then
            local cost = skill.resource and skill.resource.mpCon
            if not cost then return nil, "room_skill_cost_unknown" end
            if not c.mp or c.mp < cost then return end
            local ok, reason = p.skill(id)
            if not ok then return nil, reason end
            s.cast = now
            return
        end
    end
    return nil, "room_skill_missing"
end

-- 从主图末级折返台向上；501 从上到下，第一箱与密集台阶之间、最后一层与出口之间是长绳。
local next_floor = {
    [-3510] = -3378,
    [-2461] = -2350,
    [-2350] = -2241,
    [-2241] = -2132,
    [-2132] = -2023,
    [-2023] = -1914,
    [-1914] = -1805,
}

function M.blink_route(y, goal)
    if goal == -1291 then return -145, -1176, -1291 end
    if y < -3378 then return -90, -3510, -3378 end
    if y < -2461 then return -90, -2461, -2350 end
    if y < goal and next_floor[y] then return -90, y, next_floor[y] end
end

function M.blink(ctx, s, goal)
    local p, c, now = ctx.game.player, ctx.game.character, ctx.tick.time
    local y = math.floor(c.y + 0.5)
    if s.dest then
        if c.on_ground and (y == s.dest or s.dest == -1291 and y == -1276) then
            p.skill(nil)
            p.move(nil)
            s.dest, s.aim, s.cast = nil, nil, nil
            -- 原版在消费瞬移落点后才开始 600ms 冷却。相邻层未破箱就继续下行时也要等。
            s.next_blink = now + 0.6
            return
        end
        if now - s.aim >= 0.1 then return cast(ctx, s, teleports) end
        return
    end
    if c.on_ground and (y == goal or goal == -1291 and y == -1276) then return true end
    if s.next_blink and now < s.next_blink then return end
    -- 下绳或跳离绳子时 y 可能短暂高于出发台，行程中不能据此改投上一层。
    if not s.start then
        s.x, s.start, s.landing = M.blink_route(y, goal)
        if not s.start then return nil, "room_blink_floor" end
    end
    local ok, why = travel.to(ctx, s.walk, s.x, s.start)
    if not ok then return nil, why end
    if not c.action_idle then return end
    if not p.move(s.landing < s.start and "up" or "down") then return nil, "room_blink_direction" end
    s.dest, s.aim, s.start = s.landing, now, nil
end

function M.remaining(c)
    if c.buffs_status ~= "ok" then return end
    for _, buff in ipairs(c.buffs) do
        if buff.stat == "DARKSIGHT" then
            if buff.remaining_ms and buff.remaining_ms > 0 then return buff.remaining_ms end
            return
        end
    end
    return 0
end

-- 只在安全台起步。最后一段要穿过高 1031 的绳顶守卫，再抓第二根绳；其余是两次短攀。
function M.cover(ms, reserve, moving, cast_at)
    if not ms then return "wait" end
    if moving then
        if ms < 1000 then return nil, "room_stealth_lost" end
        return "move"
    end
    if ms == 0 then return "cast" end
    if ms >= reserve then return "move" end
    if cast_at then return nil, "room_stealth_too_short" end
    return "wait"
end

function M.cross(ctx, s, x, y, reserve)
    local p, c = ctx.game.player, ctx.game.character
    if c.on_ground and math.abs(c.y - y) <= 2 then
        p.move(nil)
        p.jump(false)
        s.moving = nil
        return true
    end
    local action, reason = M.cover(M.remaining(c), reserve, s.moving, s.cast)
    if action == "cast" then
        p.move(nil)
        p.jump(false)
        return cast(ctx, s, stealth)
    elseif action ~= "move" then
        p.stop("owned")
        return nil, reason
    end
    p.skill(nil)
    s.moving, s.cast = true, nil
    local _, why = travel.to(ctx, s.walk, x, y)
    return nil, why
end

-- 没有原生取消增益接口。到达安全台才尝试短普攻解隐，未解除则等实际消退，不能隐身捡票。
function M.reveal(ctx, s)
    local p, now = ctx.game.player, ctx.tick.time
    local ms = M.remaining(ctx.game.character)
    if not ms then
        p.stop("owned")
        return
    end
    if ms == 0 then
        if s.reveal then
            p.skill(nil)
            s.reveal = nil
        end
        return true
    end
    if not s.reveal then
        p.attack()
        s.reveal = now
    elseif now - s.reveal >= 0.25 then
        p.skill(nil)
    end
end

return M
