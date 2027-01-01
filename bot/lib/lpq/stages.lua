-- 交票关先在各自的楼层/房间搜集，再到气球同层逐人交给队长。箱子和怪物不以领题为前提，
-- 在全员回来后才开说明页，避免队长正交谈时被第二关陷阱带走。
local travel = require("lib.lpq.travel")
local tickets = require("lib.lpq.tickets")
local team = require("lib.party_quest.team")
local M = {}
local floors = {
    [1] = { x = -120, y = -180, exit = -38 },
    [2] = { x = 175, y = -2643, exit = 94 },
    [3] = { x = -90, y = -1563, exit = -187 },
    [4] = { x = 60, y = -2171, exit = 175 },
    [5] = { x = 58, y = -215, exit = 128 },
    [7] = { x = 70, y = -774, exit = 179 },
    [9] = { x = 222, y = 74 },
}

local function submit(ctx, q)
    local now = ctx.tick.time
    if q.submitted then
        q.phase = "wait_clear"
        if now - q.submitted > 8 then return "failed", "lpq_submission_unconfirmed" end
        return
    end
    q.phase = q.drawn and "submit_pass" or "instructions"
    if not q.page then
        if not q.dialog and (not q.all or q.passes ~= q.target) then return end
        local text, why, done = q.talk(2040035 + q.level, q.level == 9 and q.drawn and q.clear)
        if why then return "failed", why end
        if done then
            q.submitted = now
            return
        end
        if not text then return end
        if not q.drawn and text:find("欢迎来到", 1, true) and text:find("玩具塔副本", 1, true) then
            q.page = "instructions"
        elseif q.drawn and text:find("你已经收集了所有" .. q.target .. "个", 1, true) then
            q.page = "submitted"
        else
            return "failed", "lpq_submission_rejected"
        end
    end
    local closed, why = q.reply("next")
    if why then return "failed", why end
    if not closed then return end
    if q.page == "instructions" then
        q.drawn, q.cooldown = true, now + 2
    else
        q.submitted = now
    end
    q.page = nil
end

local function collect(ctx, q)
    if q.level <= 3 then return require("lib.lpq.early").step(ctx, q.stage, q) end
    if q.level <= 5 then return require("lib.lpq.rooms").step(ctx, q.stage, q) end
    return require("lib.lpq.boss").step(ctx, q.stage, q)
end

function M.step(ctx, q)
    local c, p, now = ctx.game.character, ctx.game.player, ctx.tick.time
    local floor = floors[q.level]
    local main = q.map == q.main
    tickets.observe(ctx, q.transfer, q)
    if q.submitting and (not q.submitted or not q.clear) then return submit(ctx, q) end
    if q.clear and main then
        if q.level == 9 then
            q.phase = "wait_bonus"
            p.stop("owned")
            if now - q.opened > 8 then return "failed", "lpq_bonus_unconfirmed" end
            return
        end
        if q.is_leader and (not q.submitted or q.passes ~= 0) then
            if now - q.opened > 8 then return "failed", "lpq_submission_unconfirmed" end
            return
        end
        q.phase = "gate"
        if team.wait_gate(ctx, q) then
            p.stop("owned")
            if now - q.opened > 60 then return "failed", "gate_queue_timeout" end
            return
        end
        local _, reason = travel.portal(ctx, q.gate, floor.exit, floor.y)
        if reason then return "failed", reason end
        return
    end
    if not q.rally then
        -- 最下层的飞侠尚需隐身穿过守卫，不能因远端报齐而改走普通路线。
        local crossing = q.level == 5 and (q.stage.crossing or c.y > -200 or c.on_rope and c.y >= -215)
        if not main or crossing or not q.collect_done then
            q.fighting = q.level == 1 or q.level == 3 or q.level == 4 or q.level == 7 or q.level == 9
            local status, reason = collect(ctx, q)
            if status == "failed" then return status, reason end
            if status ~= "ready" or not main or q.bot_leader and not q.collect_done then return end
        end
        q.rally, q.fighting, q.phase = true, false, "rally"
        p.stop("owned")
        return
    end
    if not q.arrived then
        q.phase = "rally"
        local arrived, why = travel.to(ctx, q.meet, floor.x, floor.y, 8)
        if why then return "failed", why end
        if not arrived then return end
        q.arrived = true
    end
    q.phase = "wait_pass"
    local status, why = tickets.step(ctx, q.transfer, q)
    if status == "failed" then return status, why end
    if status == "submitted_ready" and q.is_leader then
        p.stop("owned")
        q.submitting = true
    end
end

return M
