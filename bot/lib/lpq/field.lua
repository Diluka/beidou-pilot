-- 关卡逐拍选择现场对象，负责判断击杀、破箱、入包及收集进度。
local attack = require("lib.party_quest.attack")
local ammo = require("lib.ammo")
local supplies = require("lib.supply.plan")
local ranges = require("lib.skill_range")
local terrain = require("lib.terrain")
local travel = require("lib.lpq.travel")
local M = {}

-- 先按本关票种和分工筛选，再比较距离；第七、九关的召唤物不是本关票。
function M.nearest(c, drops, item, accept)
    if not item then return end
    local best, distance
    for _, drop in ipairs(drops) do
        if drop.item_id == item and drop.landed and drop.x and drop.y and (not accept or accept(drop)) then
            local d = (drop.x - c.x) ^ 2 + (drop.y - c.y) ^ 2
            if not best or d < distance or d == distance and drop.object_id < best.object_id then
                best, distance = drop, d
            end
        end
    end
    return best
end

function M.loot(ctx, q, accept)
    local g = ctx.game
    if g.scene.drops_complete then return M.nearest(g.character, g.scene.drops, q.item, accept) end
end

-- 切目标或动作时撤旧意图。同一行程跨台期间，方向和跳跃须由 travel 保持到离地。
local function begin(ctx, s, q, action, target)
    local p = ctx.game.player
    p.pickup(false)
    if s.scene ~= q.scene or s.action ~= action or s.object ~= target.object_id then
        s.scene, s.action, s.object = q.scene, action, target.object_id
        s.travel, s.pick = {}, nil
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

-- 只在没有可识别单攻时允许物理职业尝试近身普攻。临时缺蓝、禁用状态等仍交给原战斗处理。
function M.basic(c, inventory, reason)
    if
        reason ~= "no_attack_skill"
        and reason ~= "skill_range_unverified"
        and reason ~= "skill_resource_unavailable"
    then
        return false
    end
    if not c.job or c.job % 1000 // 100 == 2 then return false end
    if not inventory or inventory.status ~= "ok" or not inventory.checksums_valid then return false end
    local weapon
    for _, item in ipairs(inventory.equipped or {}) do
        if item.slot == -11 then weapon = item.item_id end
    end
    if not weapon or weapon == 0 then return false end
    local family = supplies.ammo_family(weapon)
    if not family then
        local effect = ranges.resolve({ action = "attack", weapon = weapon }).effects[1]
        return effect ~= nil and effect.evidence == "melee_action_rectangle"
    end
    if family == 0 then return false end -- 特殊手套没有已核实的普通投射路径。
    local divisor = (family == 207 or family == 233) and 10000 or 1000
    for _, item in ipairs(inventory.items or {}) do
        if item.item_id // divisor == family and (item.quantity or 0) > 0 and ammo.usable(c.level, item.item_id) then
            return true
        end
    end
    return false
end

local function strike(game, target)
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

function M.fight(ctx, s, q, mob)
    local p, busy = begin(ctx, s, q, "fight", mob)
    if not p then return end
    local c, nav = ctx.game.character, ctx.scene.terrain.navigation
    -- 先实查原地射程。挂绳、腾空时仍由行程接管，不能把战斗的等待误当作已到位。
    if not busy and c.on_ground and not c.on_rope then
        local handled, reason = attack.step(ctx, s, q, mob)
        if handled then return end
        if handled == nil then
            if not M.basic(c, ctx.game.inventory, reason) then return nil, reason end
            local floor = nav and terrain.platform_at(nav, c.x, c.y, 20)
            if floor and math.abs(c.x - mob.x) <= 36 and terrain.platform_at(nav, mob.x, mob.y, 20) == floor then
                return strike(ctx.game, mob)
            end
        end
    end
    -- 阿利莎尔跳起时不把空中位置交给地面寻路。
    if nav and not terrain.platform_at(nav, mob.x, mob.y, 20) then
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
    if busy or not c.on_ground or c.on_rope or math.abs(c.x - drop.x) >= 15 or math.abs(c.y - drop.y) >= 30 then
        local _, reason = travel.to(ctx, s.travel, drop.x, drop.y, 12)
        return nil, reason
    end
    -- 拾取是保持键。与废都末关一样只脉冲一拍，留出回执和入包时间。
    local now = ctx.tick.time
    if not s.pick or now - s.pick >= 0.45 then
        local ok, why = p.pickup()
        if not ok then return nil, why end
        s.pick = now
    end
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
    return strike(ctx.game, box)
end

return M
