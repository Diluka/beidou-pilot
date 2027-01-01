-- 只从报名大厅接近警示牌。这里的短台交错，最下两级可直接竖跳，中央两级须侧跳。
local jump = require("lib.movement.jump")
local M = {}

function M.step(ctx, s, q)
    local now, c, p = ctx.tick.time, ctx.game.character, ctx.game.player
    q.phase = "signup"
    if not q.dialog and not q.all then return "failed", "lpq_missing_member" end
    if q.rejected then
        local closed, reason = q.reply("next")
        if closed or reason then return "failed", reason or "signup_rejected" end
        return
    end
    if not q.dialog then
        if now - q.start > 30 then return "failed", "lpq_approach_timeout" end
        local u, why = jump.observe(s, c, p, now)
        if not u then
            if why then return "failed", why end
            return
        end
        if not u.ready then return end
        local y = math.floor(u.y + 0.5)
        if (u.x - 189) ^ 2 + (u.y - 1670) ^ 2 > 200 ^ 2 then
            q.phase = "approach_sign"
            local x, side
            if y == 2012 then
                x = -75
            elseif y >= 1950 then
                x = -72
            elseif y == 1913 then
                x, side = -40, 1
            elseif y == 1871 then
                x, side = 7, 1
            elseif y == 1833 then
                x = 74
            elseif y < 1833 then
                x = 76
            else
                return "failed", "lpq_entrance_floor"
            end
            local aligned, reason = jump.align(p, u, x, 4)
            if aligned then
                local _, err = jump.launch(s, u, p, now, side or 0, x, "coast")
                return err and "failed" or nil, err
            end
            if reason then return "failed", reason end
            return
        end
        if math.abs(u.vx) > 3 then
            p.move(nil)
            return
        end
    end
    local text, why = q.talk(2040034)
    if why then return "failed", why end
    if text then
        if
            not text:find("另一个队伍已经进入", 1, true) and not text:find("你目前无法开始", 1, true)
        then
            return "failed", "signup_unexpected_dialog"
        end
        q.rejected = true
    end
end

return M
