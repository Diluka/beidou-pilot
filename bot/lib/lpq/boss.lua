-- 七、九关：鼠台上的掉落由机关收走。射手不追上鼠台，其余人在下层接战。
local encounter = require("lib.combat.encounter")
local skills = require("lib.combat.skills")
local field = require("lib.lpq.field")
local travel = require("lib.lpq.travel")
local M = {}

local stages = {
    [7] = {
        rats = {
            [9300170] = { x = -196, y = -990 },
            [9300169] = { x = -196, y = -1263 },
            [9300171] = { x = -196, y = -1469 },
        },
        trigger = 4001156,
        boss = 9300010,
        adds = { [9300009] = true },
        arena = { x = -110, y = -211 },
    },
    [9] = {
        rats = { [9300006] = { x = 246, y = 74 } },
        trigger = 4001022,
        boss = 9300012,
        adds = { [9300015] = true, [9300016] = true, [9300017] = true },
        arena = { x = 680, y = 184 },
    },
}

-- 与实际击鼠共用选技：实装、动作资料和单次弹药都可用后，再要求满级远程被动。
function M.shooter(game)
    local shot = skills.choose(game.character, game.inventory)
    local effect = shot and shot.effects[1]
    if not effect or effect.evidence ~= "physical_projectile" then return end
    local reach = effect.modifiers[1]
    if reach.level ~= 8 then return end
    if reach.weapon == "bow" then return "bow" end
    if reach.weapon == "claw" then return "ranged" end
end

-- 由下而上逐层击鼠，主战场就近清怪。三只战甲吹泡泡鱼同模板，按实例记录实际见过的召唤。
function M.observe(level, monsters, x, seen)
    local stage = stages[level]
    local rat, position, enemy, distance, alive
    local ids = {}
    for _, mob in ipairs(monsters) do
        if mob.active ~= false and mob.hp_percent ~= 0 then
            alive = true
            local id = mob.template_id
            local point = stage.rats[id]
            if id == stage.boss then seen[mob.object_id] = true end
            if point and mob.x and mob.y and (not position or point.y > position.y) then
                rat, position = mob, point
            elseif mob.x and mob.y and (id == stage.boss or stage.adds[id]) then
                ids[#ids + 1] = mob.object_id
                local dx = math.abs(x - mob.x)
                if not enemy or dx < distance then
                    enemy, distance = mob, dx
                end
            end
        end
    end
    local count = 0
    for _ in pairs(seen) do
        count = count + 1
    end
    return rat, position, enemy, count, alive, ids
end

-- 只派最近的托管成员收票，其他人继续应战；同距按原队顺序。
function M.collector(workers, players, drop)
    local best, distance
    for _, id in ipairs(workers) do
        local peer = players[id]
        if peer then
            local d = math.abs(peer.x - drop.x) + math.abs(peer.y - drop.y)
            if not best or d < distance then
                best, distance = id, d
            end
        end
    end
    return best
end

-- 下跳、抓绳需要持续输入；只在停手或换控制者时撤销行程。
local function stop(s, p)
    p.move(nil)
    p.jump(false)
    s.travel, s.field = nil, nil
end

function M.step(ctx, s, q)
    local g, stage = ctx.game, stages[q.level]
    local c, p, scene = g.character, g.player, g.scene
    p.pickup(false)
    if not q.hold then p.skill(nil) end
    local ready = q.clear or q.collect_done or q.total >= q.target
    if ready or q.hold or not scene.monsters_complete then
        stop(s, p)
        s.empty = nil
        if ready then return "ready" end
        return
    end

    s.seen = s.seen or {}
    s.triggers = s.triggers or {}
    local rat, point, enemy, count, alive, ids = M.observe(q.level, scene.monsters, c.x, s.seen)
    if count > (s.count or 0) then
        s.count = count
        g.log(("时空裂缝第%d关，已见首领%d 共%d只"):format(q.level, stage.boss, count))
    end
    local pass
    for _, drop in ipairs(scene.drops or {}) do
        if drop.item_id == q.item or (not drop.item_id and not drop.money) then pass = true end
        if drop.landed and drop.x and drop.y and drop.item_id == stage.trigger and not s.triggers[drop.object_id] then
            g.log(("时空裂缝留给机关 %d (%g,%g)"):format(drop.item_id, drop.x, drop.y))
            s.triggers[drop.object_id] = true
        end
    end

    -- 真人队长可能自己拾走部分票。见齐召唤后，沿用废都末关的掉落观察窗口，
    -- 避开怪物消失到掉落出现的间隔。仅通知可回去交接，不据此断定通关。
    if not q.bot_leader and count >= q.target and not alive and scene.drops_complete and not pass then
        s.empty = s.empty or ctx.tick.time
        if ctx.tick.time - s.empty >= 2.2 then
            stop(s, p)
            return "ready"
        end
    else
        s.empty = nil
    end

    local shoot = rat and c.id == q.roles.ranged
    local drop = field.loot(ctx, q, function(item) return M.collector(q.workers, q.players, item) == c.id end)
    if shoot or (not drop and (not enemy or s.support)) then
        if s.field then stop(s, p) end
        s.travel = s.travel or {}
        -- 机关约五秒才召唤，不追上鼠台；队友先到接战层等待。
        q.phase = shoot and "shoot_rat" or "wait_summon"
        local dest = shoot and point or stage.arena
        local arrived, reason = travel.to(ctx, s.travel, dest.x, dest.y, shoot and 6 or 10)
        if reason then return "failed", reason end
        if not shoot or not arrived then return end
        p.jump(false)
        -- 老鼠会在小台上往返；超出投射带时等它回来，不向断崖外追击。
        local handled, why = encounter.target(ctx, q, rat, true)
        if handled == nil then return "failed", why end
        return
    end

    if s.travel then stop(s, p) end
    s.field = s.field or {}
    if drop then
        q.phase = "boss_pickup"
        local _, reason = field.take(ctx, s.field, q, drop)
        if reason then return "failed", reason end
    else
        q.phase = "boss_fight"
        local _, reason = field.fight(ctx, s.field, q, enemy, ids)
        if
            reason == "no_attack_skill"
            or reason == "skill_range_unverified"
            or reason == "skill_resource_unavailable"
        then
            s.support = true
            g.log("时空裂缝无可用单攻，改为协助收票：" .. reason)
        elseif reason then
            return "failed", reason
        end
    end
end

return M
