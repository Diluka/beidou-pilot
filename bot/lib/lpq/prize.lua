-- 首领交证后全队被送进限时奖励房，倒计时结束再各自找 NPC。提前退场不算领奖。
local travel = require("lib.lpq.travel")
local field = require("lib.lpq.field")
local pool = require("lib.agent.goal_pool")
local M = {}

local function bonus(ctx, q)
    local g = ctx.game
    local c, scene = g.character, g.scene
    q.phase = "bonus"
    if q.wait_timer then
        g.player.stop("owned")
        return
    end
    -- 只排两类需求。掉落落地前仍可开箱，下一拍重看距离和箱子终态。
    local drop, box, nearest, distance
    for _, item in ipairs(scene.drops or {}) do
        if item.landed and item.x and item.y and math.abs(item.y - c.y) < 30 then
            local d = math.abs(item.x - c.x)
            if d < 100 and (not nearest or d < nearest) then
                drop, nearest = item, d
            end
        end
    end
    for _, reactor in ipairs(scene.party_events.reactors or {}) do
        if reactor.template_id == 2202004 and reactor.state < 4 then
            local d = (reactor.x - c.x) ^ 2 + (reactor.y - c.y) ^ 2
            if not distance or d < distance then
                box, distance = reactor, d
            end
        end
    end
    local s = q.stage
    s.goals = s.goals or pool.new()
    pool.update(s.goals, "pickup", drop, pool.URGENT, not scene.drops_complete and "drops_incomplete")
    pool.update(s.goals, "break_box", box, pool.NORMAL)
    local goal = pool.first(s.goals)
    if not goal then
        g.player.stop("owned")
        return
    end
    local take = goal.id == "pickup"
    local _, why = (take and field.take or field.box)(ctx, s, q, take and drop or box)
    if why then
        -- 额外箱子不是领取通关奖励的前置条件。停止当前动作，等服务器自动换图。
        g.player.stop("owned")
        q.wait_timer = true
        g.log("时空裂缝等待奖励倒计时：" .. why)
    end
end

local function stock(inv)
    if inv.status ~= "ok" or not inv.checksums_valid or #inv.unavailable ~= 0 then return end
    local items = {}
    for _, item in ipairs(inv.items) do
        if item.inventory_type == 1 or item.inventory_type == 2 or item.inventory_type == 4 then
            items[item.item_id] = (items[item.item_id] or 0) + (item.quantity or 1)
        end
    end
    return items
end

function M.home(ctx, q)
    if q.level == 0 then return "failed", "lpq_left_early" end
    if
        q.level ~= 11
        or not q.before
        or not (q.replied or q.dialog and q.dialog.reply and (q.dialog.reply.sent or q.dialog.reply.pending))
    then
        return "failed", "unexpected_map"
    end
    local items = stock(ctx.game.inventory)
    for id, n in pairs(items or {}) do
        if n > (q.before[id] or 0) then
            ctx.game.log(("时空裂缝领奖入包 %d 数量%d"):format(id, n - (q.before[id] or 0)))
            return "done", "lpq_rewarded"
        end
    end
    q.home = q.home or ctx.tick.time
    if ctx.tick.time - q.home > 5 then return "failed", "lpq_reward_unconfirmed" end
    return true
end

function M.step(ctx, q)
    local now = ctx.tick.time
    if q.level == 10 then
        if now - q.start > 75 then return "failed", "lpq_bonus_timeout" end
        return bonus(ctx, q)
    end
    local exit = q.level == 0
    q.phase = exit and "return_lobby" or "claim_prize"
    if q.replied then
        if now - q.replied > 8 then return "failed", "prize_warp_unconfirmed" end
        return
    end
    if not q.dialog then
        ctx.game.player.pickup(false)
        if not exit then
            local reached, why = travel.to(ctx, q.meet, 190, -1133)
            if why then return "failed", why end
            if not reached then return end
        end
    end
    if not q.page then
        local text, why = q.talk(exit and 2040047 or 2040035)
        if why then return "failed", why end
        if not text then return end
        if not text:find(exit and "返回招募地图" or "这是你的奖品", 1, true) then
            return "failed", "unexpected_prize_dialog"
        end
        q.page = true
    end
    if not exit and not q.before then
        q.before = stock(ctx.game.inventory)
        if not q.before then return "failed", "lpq_inventory_unavailable" end
    end
    local replied, why = q.reply("next")
    if why then return "failed", why end
    if not replied then return end
    if ctx.game.dialog.dialog_open then
        local body = table.concat(ctx.game.dialog.lines or {}, "")
        return "failed", body:find("没有空位", 1, true) and "prize_inventory_full" or "unexpected_prize_page"
    end
    q.replied = now
end

return M
