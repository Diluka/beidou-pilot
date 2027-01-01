-- 关卡逐拍选择现场对象，负责判断击杀、破箱、入包及收集进度。
local encounter = require("lib.combat.encounter")
local terrain = require("lib.terrain")
local travel = require("lib.lpq.travel")
local loot = require("lib.loot")
local M = {}

function M.loot(ctx, q, s, accept)
    local g = ctx.game
    if not g.scene.drops_complete then return end
    local preferred = s and s.action == "take" and s.scene == q.scene and s.object
    return loot.nearest(g.character, g.scene.drops, q.item, accept, preferred)
end

-- 切目标或动作时撤旧意图。同一行程跨台期间，方向和跳跃须由 travel 保持到离地。
local function begin(ctx, s, q, action, target)
    local p = ctx.game.player
    p.pickup(false)
    if s.scene ~= q.scene or s.action ~= action or s.object ~= target.object_id then
        s.scene, s.action, s.object = q.scene, action, target.object_id
        s.travel, s.pick = {}, nil
        if action == "take" then
            ctx.game.log(("取物 %s id=%s (%g,%g)"):format(target.item_id, target.object_id, target.x, target.y))
        end
    end
    local busy = travel.busy(s.travel)
    if q.hold or not busy then
        p.move(nil)
        p.jump(false)
    end
    if q.hold then return end
    p.skill(nil)
    return p, busy
end

-- 木箱是机关，不是战斗目标，必须走原版普通攻击而非角色选技。
local function strike_box(game, target)
    local c, p = game.character, game.player
    local facing = game.world.facing and game.world.facing:lower()
    if facing ~= "left" and facing ~= "right" then return end
    local direction = target.x < c.x and "left" or "right"
    local ok, reason
    if c.x ~= target.x and facing ~= direction then
        if not c.action_idle then return end
        ok, reason = p.move(direction)
    else
        ok, reason = p.attack()
    end
    if not ok then return nil, reason end
end

function M.fight(ctx, s, q, mob, ids)
    local p, busy = begin(ctx, s, q, "fight", mob)
    if not p then return end
    -- 战斗选的射击点可能和怪物不在同一平台。在途改追怪物脚点会撤掉刚规划的跳跃或绳段。
    if busy then
        local _, reason = travel.to(ctx, s.travel, s.travel.x, s.travel.y, 8)
        return nil, reason
    end
    local c, nav = ctx.game.character, ctx.scene.terrain.navigation
    -- 先实查原地射程。挂绳、腾空时仍由行程接管，不能把战斗的等待误当作已到位。
    if c.on_ground and not c.on_rope then
        local handled, reason, _, stance = encounter.target(ctx, q, mob, false, ids)
        if handled or reason then return nil, reason end
        if stance.x then
            local _, why = travel.to(ctx, s.travel, stance.x, stance.y, 8)
            return nil, why
        end
    end
    -- 追击也只能走到战场内的实际脚点，不能跟着离地目标去机关台。
    if q.stance_top and mob.y < q.stance_top or nav and not terrain.platform_at(nav, mob.x, mob.y, 20) then
        p.move(nil)
        p.jump(false)
        return
    end
    local _, reason = travel.to(ctx, s.travel, mob.x, mob.y, 8)
    return nil, reason
end

function M.take(ctx, s, q, drop)
    local p, busy = begin(ctx, s, q, "take", drop)
    if not p or not drop.landed or (q.map ~= 922011000 and (not q.item or drop.item_id ~= q.item)) then return end
    local c = ctx.game.character
    local x, margin = loot.stand(drop.x, q.card and q.card.wall)
    if busy or not c.on_ground or c.on_rope or math.abs(c.x - x) > margin or math.abs(c.y - drop.y) >= 30 then
        local _, reason = travel.to(ctx, s.travel, x, drop.y, margin)
        return nil, reason
    end
    return loot.pulse(p, s, drop, ctx.tick.time)
end

-- 箱子可能紧贴短台一端（如二关 -214,-738），从较宽一侧留出停步和转身距离。
function M.box_x(platform, x)
    if x - platform.left >= platform.right - x then return math.max(platform.left + 12, x - 20) end
    return math.min(platform.right - 12, x + 20)
end

function M.box(ctx, s, q, box)
    local p, busy = begin(ctx, s, q, "box", box)
    if not p then return end
    local c, nav = ctx.game.character, ctx.scene.terrain.navigation
    local floor = nav and terrain.platform_at(nav, box.x, box.y, 20)
    if not floor then return nil, "lpq_box_floor_unknown" end
    if
        busy
        or not c.on_ground
        or c.on_rope
        or math.abs(c.x - box.x) > 36
        or terrain.platform_at(nav, c.x, c.y, 20) ~= floor
    then
        local x = M.box_x(nav.platforms[floor], box.x)
        local _, reason = travel.to(ctx, s.travel, x, box.y, 7)
        return nil, reason
    end
    return strike_box(ctx.game, box)
end

return M
