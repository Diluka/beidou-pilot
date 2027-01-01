-- 排队与站位由各关确认。方向槽接受首次按上后，只松键等换图，不靠重按确认结果。
local crossing = require("lib.movement.crossing")
local M = {}

function M.press(ctx, s, timeout)
    local c, p, now = ctx.game.character, ctx.game.player, ctx.tick.time
    if s.enter then
        if now - s.enter >= 0.3 then p.move(nil) end
        if now - s.enter > timeout then return "gate_not_confirmed" end
        return
    end
    s.wait_input = s.wait_input or now
    if now - s.wait_input > timeout then return "gate_input_unavailable" end
    if not c.on_ground or not c.action_idle or not crossing.released(p) then return end
    local velocity = c.physics and c.physics.velocity
    if s.portal and not crossing.settled(s, now, velocity and velocity.x) then return end
    if s.not_before and now < s.not_before then return end
    if not ctx.tick.await_slot("move_y") then return end
    local accepted, reason = p.move("up", "protected")
    if not accepted then return reason or "gate_input_rejected" end
    s.enter = now
    ctx.game.log(("组队过门 按上受理 图%d 位置%g,%g"):format(ctx.game.world.map_id, c.x, c.y))
end

return M
