-- 第五关：三层战场之间只有同图门，回程还需爬绳、跨台。
local attack = require("lib.combat.opportunity")
local encounter = require("lib.combat.encounter")
local loot = require("lib.loot")
local focus = require("lib.combat.focus")
local walk = require("lib.movement.walk")
local pool = require("lib.agent.goal_pool")
local M = {}

local heights = { -2175, -1455, -435 }
local ladders = { 475, -28, 395 }
local battles = { [9300002] = 1, [9300000] = 2, [9300003] = 3 }
local pass_id = 4001008
local arena = { from = -290, to = 561 }

-- 本端的空列表不是全图清场证明。每层都要落地查过，随后任何一层重新见怪、见证都补查。
local function observe(ctx, s, q, floor)
    local scene, x = ctx.game.scene, ctx.game.character.x
    local view = focus.observe(ctx, s)
    local target, pass, add, airborne
    local candidates, dd, ad = {}, math.huge, 100
    for _, mob in ipairs(scene.monsters or {}) do
        if mob.active ~= false and mob.hp_percent ~= 0 then
            local layer = battles[mob.template_id]
            local dx = math.abs(mob.x - x)
            if layer then
                s.pending[layer] = true
                if layer == floor and math.abs(mob.y - heights[layer]) < 57 then
                    local row = { mob = mob, here = true, distance = dx }
                    candidates[#candidates + 1] = row
                    if not target or dx < target.distance then target = row end
                elseif layer == floor then
                    -- 主怪跳起时不抢打杂兵，也不能把本层判空。
                    airborne = mob
                end
            elseif floor == 3 and math.abs(mob.y - heights[3]) < 57 and dx < ad then
                -- 王死后只处理身边阻路的小怪，不追逐无关掉落。
                add, ad = mob, dx
            end
        end
    end
    for _, item in ipairs(scene.drops or {}) do
        if item.item_id == pass_id then
            for layer, y in ipairs(heights) do
                if math.abs(item.y - y) < 135 then
                    s.pending[layer] = true
                    local dx = math.abs(item.x - x)
                    if layer == floor and dx < dd then
                        pass, dd = item, dx
                    end
                    break
                end
            end
        end
    end
    if not target then return airborne or not pass and add or nil, pass, dd end
    local ready = attack.ready(ctx, candidates, arena, 0, view)
        or attack.swing(ctx, s, q, target.mob, candidates)
    local choice = ready or focus.pick(view, candidates, target)
    return choice.mob, pass, dd, ready
end

function M.step(ctx, s, q)
    local g, t = ctx.game, ctx.tick.time
    local c, p, scene = g.character, g.player, g.scene
    p.move(nil)
    p.jump(false)
    p.pickup(false)
    if not q.hold then p.skill(nil) end

    s.pending = s.pending or { true, true, true }
    if q.clear or (q.returning and not s.recalled) then
        s.pending, s.recalled = {}, true
    end
    local x, y, pose = c.x, c.y, c.physics
    if c.on_ground and pose and pose.on_ground and pose.y then y = math.floor(pose.y + 0.5) end
    local floor
    if c.on_ground then
        for index, height in ipairs(heights) do
            if y == height then floor = index end
        end
    end
    if floor then s.unplaced = nil end
    local target, pass, distance, ready
    if not q.clear then
        target, pass, distance, ready = observe(ctx, s, q, floor)
    end
    local complete = scene.monsters_complete and scene.drops_complete
    if s.floor ~= floor or target or pass or not complete then s.empty = nil end
    s.floor = floor
    q.phase = next(s.pending) and "final_sweep" or "final_return"

    -- 真机攀绳时没有速度样本，不能等到速度恢复才继续按上。
    if c.on_rope then
        s.leap = nil
        p.move("up")
        return
    end
    if not pose or not pose.velocity or not pose.velocity.x then return end
    local vx = pose.velocity.x
    -- 门两端互通，只点按一次。落到另一端即松开，留出传送冷却时间再重试。
    if s.portal and math.abs(s.portal.y - y) < 45 then
        if t - s.portal.at < 0.18 then p.move("up") end
        if t - s.portal.at < 1.8 then return end
    end
    s.portal = nil
    if s.leap and t - s.leap < 0.48 then
        p.move("left")
        p.jump(t - s.leap < 0.13)
        return
    end
    if not c.on_ground then
        if s.climb and t - s.climb < 1 then p.move("up") end
        return
    end

    local function move(dir)
        walk.step(s, c, p, t, dir)
        if s.walk_stop and s.walk_stop.release == t then
            g.log(("废都末关行走停滞 %s (%g,%g)，松开方向"):format(dir, x, y))
        end
    end
    local function align(tx, margin)
        local dx = tx - x
        if math.abs(dx) <= margin then return math.abs(vx) < 4 end
        local dir = dx > 0 and "right" or "left"
        if dx * vx <= 0 or math.abs(dx) >= 15 or math.abs(vx) < 15 then move(dir) end
        return false
    end
    local function portal(tx)
        if align(tx, 11) and c.action_idle then
            s.portal = { at = t, y = y }
            p.move("up")
        end
    end
    local function climb(tx)
        if align(tx, 7) and c.action_idle and (not s.climb or t - s.climb > 0.7) then
            s.climb = t
            p.move("up")
            p.jump()
        end
    end
    local function cross(edge)
        if x <= edge + 31 and (not s.leap or t - s.leap > 0.75) then
            s.leap = t
            p.move("left")
            p.jump()
        else
            move("left")
        end
    end

    if floor and s.pending[floor] then
        -- 脚边落证优先；其余时候先尝试本层接战，不能出手时仍沿原路线向证靠近。
        s.goals = s.goals or pool.new()
        local close = pass and distance < 15 and pass.landed
        pool.update(s.goals, "take_pass", pass, close and pool.URGENT or pool.BACKGROUND)
        pool.update(s.goals, "clear_floor", target, pool.NORMAL)
        local goal = pool.first(s.goals)
        if goal and goal.id == "take_pass" and close then
            q.phase = "final_pickup"
            local ok, reason = loot.pulse(p, s, pass, t)
            if ok == nil then return "failed", reason end
            return
        end
        if goal and goal.id == "clear_floor" and math.abs(target.y - y) < 57 then
            if q.hold then return end
            local handled, reason, _, stance = encounter.target(ctx, q, target)
            if handled == nil then return "failed", reason end
            if handled then return end
            if stance.x and math.abs(stance.y - y) < 12 then target = stance end
        end
        local dest = pass or target
        if dest then
            align(math.max(arena.from, math.min(arena.to, dest.x)), 7)
            return
        end
        if not complete then return end
        -- 留出击杀后掉落出现和落地的时间，不以本人或机器人合计持证数推断进度。
        s.empty = s.empty or t
        if t - s.empty < 2.2 then return end
        s.pending[floor] = nil
    end

    local goal = s.pending[3] and 3 or s.pending[2] and 2 or s.pending[1] and 1
    local up = not goal or y > heights[goal]
    if y < -2600 then
        if goal then
            move(x < 147 and "right" or "left")
        elseif align(288, 10) and c.action_idle and (q.clear or (complete and q.passes ~= nil)) then
            return "gathered"
        end
    elseif y == -2445 then
        if not up then
            move("left")
        elseif x >= 372 then
            cross(372)
        else
            climb(241)
        end
    elseif y == -1755 then
        if not up then
            move("right")
        elseif x >= -123 then
            cross(-123)
        else
            portal(-225)
        end
    elseif y <= -735 and y >= -855 then
        if up and x >= 327 then
            portal(488)
        else
            move(x >= 327 and "left" or "right")
        end
    elseif floor then
        if up then
            climb(ladders[floor])
        else
            portal(floor == 1 and -222 or 444)
        end
    else
        -- 接地与显示坐标可能相差一拍。
        s.unplaced = s.unplaced or t
        if t - s.unplaced > 1 then return "failed", "final_unknown_floor" end
        return
    end
    s.unplaced = nil
end

return M
