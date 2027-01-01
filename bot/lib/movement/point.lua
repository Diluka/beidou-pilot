local terrain = require("lib.terrain")
local jump = require("lib.movement.jump")
local edges = require("lib.movement.edges")
local walk = require("lib.movement.walk")
local route = require("lib.movement.route")
local M = {}

local function stop(p, s, reason)
    p.move(nil)
    p.jump(false)
    s.path, s.action, s.floor, s.miss = nil, nil, nil, nil
    return nil, reason
end

-- 同会话的动态脚点请求。只维护目标和进度，实际移动由通用 walk/edges 推进。
function M.to(ctx, s, x, y, margin, policy, portal)
    local c, p, w, t = ctx.game.character, ctx.game.player, ctx.game.world, ctx.tick.time
    if s.scene ~= w.scene_generation or s.map ~= w.map_id then
        if s.scene then stop(p, s) end
        s.scene, s.map, s.graph, s.goal, s.enter, s.wait_input = w.scene_generation, w.map_id, nil, nil, nil, nil
    end
    if portal and s.enter and s.x == x and s.y == y then return true end
    if not s.graph then
        local data = ctx.scene.terrain
        if data.status ~= "available" then return stop(p, s, "terrain_unavailable") end
        local graph, why = route.build(data, w.map_id, c.movement or {}, policy)
        if not graph then return stop(p, s, why) end
        s.graph, s.precise = graph, true
    end
    local g = s.graph
    local goal = terrain.platform_at(g, x, y, 20)
    if not goal then return stop(p, s, "target_off_floor") end
    if s.goal ~= goal or s.portal ~= portal or portal and (s.x ~= x or s.y ~= y) then
        stop(p, s)
        s.enter, s.wait_input, s.goal, s.portal = nil, nil, goal, portal
        s.start, s.attempt = t, 0
    elseif s.last and t - s.last > 1 then
        stop(p, s)
        s.start, s.attempt = t, 0
    end
    s.last, s.x, s.y = t, x, y
    if t - s.start > 120 then return stop(p, s, "route_timeout") end
    if s.action then
        local a = s.action
        local status, reason
        if a.edge.kind == "walk" or a.edge.kind == "step" then
            if c.on_ground and terrain.platform_at(g, c.x, c.y, 5) ~= a.edge.from then
                status = "done"
            else
                local _, why = walk.approach(p, c, a.edge.destination, 0, false, false)
                status, reason = why and "failed" or "running", why
            end
        else
            local velocity = c.physics and c.physics.velocity
            status, reason = edges.step(a, t, c, p, velocity and velocity.x, nil, w)
        end
        if status == "running" then
            if t - a.started_at > 45 then return stop(p, s, "edge_timeout") end
            return
        end
        p.move(nil)
        p.jump(false)
        s.action = nil
        if status == "failed" then
            ctx.game.log(
                ("定点移动 %s %d->%d 位置%g,%g: %s"):format(a.edge.kind, a.edge.from, a.edge.to, c.x, c.y, reason)
            )
            if reason == "jump_rejected" or reason == "move_rejected" then return stop(p, s, reason) end
            s.path = nil
            s.miss = a.miss
        else
            s.index = s.index + 1
            s.miss = nil
            local next_edge = s.path[s.index]
            if a.rope and a.rope.active and next_edge and next_edge.rope_index == a.rope.index then
                s.action =
                    edges.new(next_edge, g, c, t, { rope_active = true, rope_index = a.rope.index, motion = g.motion })
            end
        end
        return
    end
    -- 切换战斗、拾取或巡逻目标时若仍在绳上，先安全登顶，再从实落平台规划。
    if c.on_rope then
        p.jump(false)
        if not p.move("up") then return stop(p, s, "move_rejected") end
        return
    end
    p.move(nil, "y")
    local u, why = jump.observe(s, c, p, t)
    if not u then return nil, why end
    local from = terrain.platform_at(g, u.x, u.y, 5)
    if not from then return stop(p, s, "unknown_floor") end
    if from == goal then
        s.path, s.miss = nil, nil
        local aligned, rejected = walk.approach(p, u, x, margin, true)
        if not aligned or not u.ready then return nil, rejected end
        s.start, s.attempt = t, 0
        return true
    end
    if not u.ready then
        p.move(nil)
        return
    end
    local e = s.path and s.path[s.index]
    if not e or e.from ~= from then
        local path, reason = route.plan(g, from, goal, { start_x = u.x, goal_x = x })
        if not path then return stop(p, s, reason) end
        s.path, s.index, e = path, 1, path[1]
    end
    if s.from ~= from then
        s.from, s.attempt, s.miss = from, 0, nil
    end
    s.attempt = s.attempt + 1
    if s.attempt > 5 then return stop(p, s, "stuck_" .. e.kind .. ":" .. from .. ":" .. e.to) end
    if e.kind == "walk" or e.kind == "step" then
        s.action = { edge = e, graph = g, started_at = t }
    else
        if g.motion and ctx.game.scene.monsters_complete then route.clear_column(g, e, ctx.game.scene.monsters) end
        s.action = edges.new(e, g, c, t, { motion = g.motion, miss = s.miss })
    end
    s.floor = nil
end

function M.busy(s) return s.action ~= nil end

return M
