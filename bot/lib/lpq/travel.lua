local terrain = require("lib.terrain")
local jump = require("lib.movement.jump")
local edges = require("lib.movement.edges")
local gate = require("lib.party_quest.gate")
local climb = require("lib.lpq.climb")
local M = {}

local function stop(p, s, reason)
    p.move(nil)
    p.jump(false)
    s.path, s.action, s.floor, s.miss = nil, nil, nil, nil
    return nil, reason
end

local function move(ctx, s, x, y, margin, portal)
    local c, p, w, t = ctx.game.character, ctx.game.player, ctx.game.world, ctx.tick.time
    if s.scene ~= w.scene_generation or s.map ~= w.map_id then
        if s.scene then stop(p, s) end
        s.scene, s.map, s.graph, s.goal, s.enter, s.wait_input = w.scene_generation, w.map_id, nil, nil, nil, nil
    end
    if portal and s.enter and s.x == x and s.y == y then return nil, gate.press(ctx, s, 6) end
    if not s.graph then
        local data = ctx.scene.terrain
        if data.status ~= "available" then return stop(p, s, "terrain_unavailable") end
        local graph, why = climb.build(data.navigation, c.movement or {})
        if not graph then return stop(p, s, why) end
        s.graph, s.precise = graph, true
    end
    local g = s.graph
    local goal = terrain.platform_at(g, x, y, 20)
    if not goal then return stop(p, s, "tower_target_off_floor") end
    if s.goal ~= goal or s.portal ~= portal or portal and (s.x ~= x or s.y ~= y) then
        stop(p, s)
        s.enter, s.wait_input, s.goal, s.portal = nil, nil, goal, portal
        s.start, s.attempt = t, 0
    elseif s.last and t - s.last > 1 then
        stop(p, s)
        s.start, s.attempt = t, 0
    end
    s.last, s.x, s.y = t, x, y
    if t - s.start > 120 then return stop(p, s, "tower_route_timeout") end
    if s.action then
        local a = s.action
        local status, reason
        if a.edge.kind == "rope_grab" or a.edge.kind == "walkoff" then
            status, reason = climb.step(ctx, a)
        elseif a.edge.kind == "walk" or a.edge.kind == "step" then
            if c.on_ground and terrain.platform_at(g, c.x, c.y, 5) ~= a.edge.from then
                status = "done"
            elseif not jump.move(p, a.edge.destination - a.edge.x) then
                status, reason = "failed", "move_rejected"
            else
                status = "running"
            end
        else
            local velocity = c.physics and c.physics.velocity
            status, reason = edges.step(a, t, c, p, velocity and velocity.x)
        end
        if status == "running" then
            if t - a.started_at > 45 then return stop(p, s, "tower_edge_timeout") end
            return
        end
        p.move(nil)
        p.jump(false)
        s.action = nil
        if status == "failed" then
            ctx.game.log(
                ("塔内移动 %s %d->%d 位置%g,%g: %s"):format(a.edge.kind, a.edge.from, a.edge.to, c.x, c.y, reason)
            )
            if reason == "jump_rejected" or reason == "move_rejected" then return stop(p, s, reason) end
            s.path = nil
            s.miss = a.miss
        else
            s.index = s.index + 1
            s.miss = nil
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
    if not from then return stop(p, s, "tower_unknown_floor") end
    if from == goal then
        s.path, s.miss = nil, nil
        local aligned, rejected = jump.align(p, u, x, margin)
        if not aligned or not u.ready then return nil, rejected end
        s.start, s.attempt = t, 0
        if portal then return nil, gate.press(ctx, s, 6) end
        return true
    end
    if not u.ready then
        p.move(nil)
        return
    end
    local e = s.path and s.path[s.index]
    if not e or e.from ~= from then
        local path, reason = climb.plan(g, s.map, from, goal, u.x, x)
        if not path then return stop(p, s, reason) end
        s.path, s.index, e = path, 1, path[1]
    end
    if s.from ~= from then
        s.from, s.attempt, s.miss = from, 0, nil
    end
    s.attempt = s.attempt + 1
    if s.attempt > 5 then return stop(p, s, "tower_stuck_" .. e.kind .. ":" .. from .. ":" .. e.to) end
    if e.kind == "walk" or e.kind == "step" or e.kind == "walkoff" then
        s.action = { edge = e, graph = g, started_at = t }
    else
        s.action = edges.new(e, g, c, t, { motion = g.motion, miss = s.miss })
    end
    s.floor = nil
end

function M.to(ctx, s, x, y, margin) return move(ctx, s, x, y, margin or 10, false) end

function M.portal(ctx, s, x, y) return move(ctx, s, x, y, 8, true) end

function M.busy(s) return s.action ~= nil end

return M
