-- 交十证只通关。每个人（包括队长）都要重新找克鲁特领奖，再分别找两张图的内拉。
local final = require("lib.kpq.final")
local M = {}

local pages = {
    [103000804] = { npc = 9020001, text = "小奖品", reply = "next", phase = "claim_prize" },
    [103000805] = {
        npc = 9020002,
        text = "准备好离开这张地图",
        reply = "yes",
        phase = "exit_bonus",
        x = 567,
        y = 165,
    },
    [103000890] = { npc = 9020002, text = "返回城市", reply = "next", phase = "return_town", x = -1060, y = 112 },
}

function M.step(ctx, s, q)
    local g, t = ctx.game, ctx.tick.time
    local c, p, map = g.character, g.player, g.world.map_id
    local page = pages[map]
    p.move(nil)
    p.jump(false)
    p.pickup(false)
    if not q.hold then p.skill(nil) end
    if not page then return "failed", "unexpected_prize_map" end
    q.phase = page.phase
    if s.replied then
        -- 原窗口关闭不代表领取或传送成功。只允许主控观察到实际换图后开始下一段。
        if t - s.replied > 5 then return "failed", "prize_warp_unconfirmed" end
        return
    end
    if not s.talking then
        if map == 103000804 then
            if not q.clear then return end
            -- 队长刚关掉同一 NPC 的交证页。实测紧接着交谈可能不出领奖页，
            -- 在首次派发前留出冷却，不把没有弹窗当作允许重试的信号。
            if q.is_leader and q.closed and t - q.closed < 2 then return end
            s.route = s.route or {}
            local status, reason = final.step(ctx, s.route, q)
            if status ~= "gathered" then return status, reason end
            q.phase = page.phase
        else
            s.start = s.start or t
            if t - s.start > 20 then return "failed", "nella_approach_timeout" end
            local pose = c.physics
            if not c.on_ground or not pose or not pose.velocity or not pose.velocity.x then return end
            local dx = page.x - c.x
            if math.abs(dx) > 10 then
                p.move(dx > 0 and "right" or "left")
                return
            end
            if math.abs(pose.velocity.x) > 4 or not c.action_idle then return end
            -- 退场图要先跳上小台，站稳后双击视口中可见的内拉。
            if map == 103000890 and c.y > 120 and (not s.launch or t - s.launch > 1) then
                s.launch = t
                p.jump()
            end
            if c.y ~= page.y then return end
        end
        s.talking = true
    end
    if not s.answer then
        local text, reason = q.talk(page.npc)
        if reason then return "failed", reason end
        if not text then return end
        if not text:find(page.text, 1, true) then return "failed", "unexpected_prize_dialog" end
        s.answer = page.reply
        return
    end
    local replied, reason = q.reply(s.answer)
    if reason then return "failed", reason end
    if not replied then return end
    local dialog = g.dialog
    if dialog and dialog.dialog_open then
        if
            map == 103000804
            and dialog.npc_id == page.npc
            and table.concat(dialog.lines or {}):find("背包里腾出空间", 1, true)
        then
            return "failed", "prize_inventory_full"
        end
        return "failed", "unexpected_prize_page"
    end
    s.replied = t
end

return M
