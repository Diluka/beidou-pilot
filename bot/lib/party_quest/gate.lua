-- 排队与站位由各关确认。按上受理不代表换图；到达仍由外层核对真实地图或落点。
local crossing = require("lib.movement.crossing")
local M = {}

function M.press(ctx, s, timeout, aligned)
    local c, p, now = ctx.game.character, ctx.game.player, ctx.tick.time
    local w, pose = ctx.game.world, c.physics
    local pulse = s.portal or aligned
    if s.enter then
        local elapsed = now - (s.pressed_at or s.enter)
        if elapsed >= (pulse and 0.10 or 0.3) then p.move(nil) end
        if now - s.enter >= timeout then return "gate_not_confirmed" end
        -- 方向键有时没有触发门。仅原场景、原脚点、物理持续更新、确已松键时再给边沿。
        -- 不延长初始期限；加载中、被挤走或已经到下一排都不得补按。
        local origin = s.origin
        if
            not pulse
            or elapsed < 2
            or not origin
            or not w.ready
            or w.scene_generation ~= origin.scene
            or w.map_id ~= origin.map
            or not pose
            or not pose.on_ground
            or not pose.update_id
            or pose.update_id <= origin.update
            or c.x ~= origin.x
            or c.y ~= origin.y
        then
            return
        end
    else
        s.wait_input = s.wait_input or now
        if now - s.wait_input > timeout then return "gate_input_unavailable" end
    end
    if not c.on_ground or not c.action_idle or not crossing.released(p) then return end
    local velocity = c.physics and c.physics.velocity
    if s.portal and not crossing.settled(s, now, velocity and velocity.x) then return end
    if s.not_before and now < s.not_before then return end
    if not ctx.tick.await_slot("move_y") then return end
    local accepted, reason = p.move("up", "protected")
    if not accepted then return reason or "gate_input_rejected" end
    s.enter, s.pressed_at = s.enter or now, now
    s.origin = nil
    if pulse and pose and pose.update_id then
        s.origin = { map = w.map_id, scene = w.scene_generation, x = c.x, y = c.y, update = pose.update_id }
    end
    ctx.game.log(("组队过门 按上受理 图%d 位置%g,%g"):format(ctx.game.world.map_id, c.x, c.y))
end

return M
