-- 塔内没有可用的同图捷径。只补本地导航副本，不改变原生快照或普通狩猎路线。
local terrain = require("lib.terrain")
local edges = require("lib.movement.edges")
local jump = require("lib.movement.jump")
local M = {}

function M.build(navigation, motion)
    local g, reason = terrain.build(navigation)
    if not g then return nil, reason end
    local speed, height = motion.max_speed or 125, motion.max_jump_height or 77.00625
    g.motion = { speed = speed, jump = height }
    g.blocked = {}
    local model = {}
    for k, v in pairs(g.model) do
        model[k] = v
    end
    model.jump_rise = height
    g.model = model
    -- 第三关有连续 76、77 像素高的踏板。静态 75 像素候选会断路；用角色跳高
    -- 提交重合区，交 terrain.plan 验证整个起跳区、顶点遮挡和真正能落脚的最高层。
    local jumps = {}
    for i, source in ipairs(g.platforms) do
        for j, target in ipairs(g.platforms) do
            local left = math.max(source.left, target.left)
            local right = math.min(source.right, target.right)
            local rise = source.segments[3] - target.segments[3]
            -- 首关 -506→-572 等连续短台只重合 11px。直接助跑容易越过起跳窗；
            -- 中间有宽踏板时按两次竖跳处理，由通用规划逐次核验净空。
            if rise > 0 and rise <= height and right - left < 16 and left <= right + 30 then
                for k, mid in ipairs(g.platforms) do
                    local y = mid.segments[3]
                    if
                        y < source.segments[3]
                        and y > target.segments[3]
                        and math.min(source.right, mid.right) - math.max(source.left, mid.left) >= 16
                        and math.min(mid.right, target.right) - math.max(mid.left, target.left) >= 16
                    then
                        g.blocked[i .. ":" .. j .. ":horizontal_jump"] = true
                        break
                    end
                end
            end
            -- 折返台两端高差 13，斜坡精确高度由 vertical_launch 插值复核。
            if left <= right and rise > 0 and rise <= height + 13 then
                local x = (left + right) / 2
                -- 第二关两个接壤但不等高的平台不能原地跳，须跨过接缝。
                local offset = left == right and (source.right == left and 8 or -8) or 0
                local n = #jumps
                jumps[n + 1], jumps[n + 2], jumps[n + 3], jumps[n + 4], jumps[n + 5] =
                    i, j, x - offset, x + offset, rise
            elseif left > right and rise >= -height - model.drop_max and rise <= height then
                -- 原通用规划允许最后尝试超出参考跳距的横跳。一关两翼相隔百余像素，
                -- 这里需先登上横跨两翼的宽台再下穿，不能拿不可能的横跳作回程。
                local flight = math.sqrt(height / 1000) + math.sqrt(math.max(0, height - rise) / 1000)
                if left - right + 5 > speed * flight then g.blocked[i .. ":" .. j] = true end
            end
        end
    end
    local c = g.candidates
    local steps = {}
    for k = 1, #c.step, 5 do
        local dst = c.step[k + 4] > 0 and jumps or steps
        for j = k, k + 4 do
            dst[#dst + 1] = c.step[j]
        end
    end
    for k = 1, #c.jumpup, 5 do
        if c.jumpup[k + 2] ~= c.jumpup[k + 3] then
            for j = k, k + 4 do
                jumps[#jumps + 1] = c.jumpup[j]
            end
        end
    end
    g.candidates = { jumpup = jumps, step = steps, drop = c.drop, walk = c.walk, rope = c.rope }
    return g
end

function M.plan(g, map, from, to, x, goal)
    local options = {
        speed = g.motion.speed,
        max_jump_height = g.motion.jump,
        blocked = g.blocked,
        start_x = x,
        goal_x = goal,
        allow_overhead_drop = true,
        allow_walkoff_drop = true,
    }
    local source, target = g.platforms[from], g.platforms[to]
    local path, why = terrain.plan(g, from, to, options)
    if not path and why == "no_path" then
        -- 右翼短踏板走出右沿便落回下一块踏板或 -1728 大台。长绳房两侧台
        -- 离轴 150~180px，原地跳抓不到绳；向中间走落，在下方宽台重新抓绳。
        local side
        if map == 922010100 and source.left > 0 and source.segments[3] >= -2288 and source.segments[3] <= -1991 then
            side = 1
        elseif map == 922010201 and source.right <= -58 and source.segments[3] <= -3410 then
            side = 1
        elseif map >= 922010502 and map <= 922010505 then
            if source.left > 140 then
                side = -1
            elseif source.right < -140 then
                side = 1
            elseif target.segments[3] == -2014 then
                -- 绳顶距右侧箱台仅 476 高，不够横移。登到 -2490 后从右沿走出。
                local middle = terrain.platform_at(g, 0, -2490, 3)
                if not middle then return nil, why end
                if from ~= middle then return M.plan(g, map, from, middle, x, 0) end
                side = 1
            end
        end
        if side and (side > 0 and source.open_right or side < 0 and source.open_left) then
            return { { kind = "walkoff", from = from, to = to, side = side } }
        end
    end
    if not path then return nil, why end
    -- 连续绳节点每 40px 一个，逐节点收放方向会反复停顿。抓绳后只追踪
    -- 最后一个离绳高度；跳出、登顶、下行都以实际接地而非计划节点判定。
    local route = {}
    for _, e in ipairs(path) do
        if e.kind == "rope_leave" then
            local grab = route[#route]
            grab.to, grab.exit, grab.aim = e.to, g.rope_nodes[e.from - #g.platforms].y, e.destination
            grab.floor = grab.exit + e.rise
        elseif e.kind ~= "rope_climb" then
            if e.kind == "rope_grab" and not e.directional_launch then
                -- 二关 x=24 的轴在平台左沿 x=32 之外。直接走到 10px 抓绳范围才
                -- 制动会冲下去；按通用执行器的助跑合同，在跳跃顶点抵达绳轴。
                local a = g.platforms[e.from]
                if e.destination < a.left or e.destination > a.right then
                    local sign = e.destination < a.left and -1 or 1
                    local launch = e.destination - sign * g.motion.speed * math.sqrt(g.motion.jump / 1000)
                    e.directional_launch = {
                        sign = sign,
                        direction = sign > 0 and "right" or "left",
                        launch_x = launch,
                        min_speed = 0.8 * g.motion.speed,
                        runup_distance = (sign > 0 and launch - a.left or a.right - launch) - 8,
                        window_before = 4,
                        window_after = 4,
                    }
                elseif math.min(a.right - e.destination, e.destination - a.left) < 10 then
                    e.align = math.max(a.left + 7, math.min(a.right - 7, e.destination))
                end
            elseif e.kind == "downjump" then
                -- 通用下穿执行器会检查当前列；若刚登顶，默认走廊中点也可能正是绳轴。
                -- 给另一列留出抓绳宽度 8 与地面对齐误差 6，仍由执行器核实净空。
                local a, b = g.platforms[e.from], g.platforms[e.to]
                local l, r = math.max(a.left, b.left) + 8, math.min(a.right, b.right) - 8
                for _, rope in ipairs(g.ropes) do
                    if math.abs(rope.x - e.x) <= 14 and rope.y2 > a.segments[3] and rope.y1 < b.segments[3] then
                        if rope.x + 16 <= r then
                            e.x = rope.x + 16
                        elseif rope.x - 16 >= l then
                            e.x = rope.x - 16
                        end
                    end
                end
            elseif e.kind == "horizontal_jump" and e.rise > 0 then
                -- 一关 -713 到 -751 的缺口宽 49。普通移速的可用距离约 59，
                -- 默认离沿 8 再提前 8 起跳会落空，因此将窗口收至台沿内的最后一拍。
                local d = e.directional_launch
                local a, b = g.platforms[e.from], g.platforms[e.to]
                local gap = math.max(a.left - b.right, b.left - a.right)
                local h = g.motion.jump
                local reach = g.motion.speed * (math.sqrt(h / 1000) + math.sqrt((h - e.rise) / 1000))
                if gap > 0 and gap + 16 > reach then
                    d.launch_x = (d.sign > 0 and a.right or a.left) - d.sign * 6
                    d.window_before, d.window_after = 0, 5
                end
            end
            route[#route + 1] = e
        end
    end
    return route
end

function M.step(ctx, a)
    local c, p, t = ctx.game.character, ctx.game.player, ctx.tick.time
    local e = a.edge
    if e.kind == "walkoff" then
        if not c.on_ground then
            a.falling = true
            p.move(nil)
        elseif a.falling or terrain.platform_at(a.graph, c.x, c.y, 5) ~= e.from then
            return "done"
        elseif not jump.move(p, e.side) then
            return "failed", "move_rejected"
        end
        return "running"
    end
    if not c.on_rope then
        if a.attached then
            if c.on_ground then return "done" end
            if a.leap then
                if t - a.leap >= 0.15 then p.jump(false) end
                if not jump.move(p, e.aim - c.x) then return "failed", "move_rejected" end
            else
                p.move(nil)
            end
            return "running"
        end
        -- 501 禁止下穿。站在绳顶按下即可，不能按下加跳来代替沿绳下降。
        if e.align and a.phase == "align" or e.rise > 10 and not e.directional_launch then
            local u, reason = jump.observe(a, c, p, t)
            if reason then return "failed", reason end
            if not u then return "running" end
            local aligned, why = jump.align(p, u, e.align or e.destination, 3)
            if why then return "failed", why end
            if not aligned or not u.ready then return "running" end
            if e.rise > 10 then
                if not p.move("down") then return "failed", "move_rejected" end
                return "running"
            end
        end
        local velocity = c.physics and c.physics.velocity
        return edges.step(a, t, c, p, velocity and velocity.x)
    end
    if math.abs(c.x - e.destination) > 10 then return "failed", "rope_mismatch" end
    if not a.attached then
        p.jump(false)
        p.move(nil)
        a.attached = true
        return "running"
    end
    local direction
    if math.abs(e.aim - e.destination) <= 8 then
        direction = e.floor > e.exit and "down" or "up"
    elseif math.abs(e.exit - c.y) > 6 and not a.primed then
        direction = e.exit < c.y and "up" or "down"
    else
        p.move(nil, "y")
        if not jump.move(p, e.aim - e.destination) then return "failed", "move_rejected" end
        if not a.primed then
            a.primed = t
        elseif not a.leap and t - a.primed >= 0.06 then
            if not p.jump() then return "failed", "jump_rejected" end
            a.leap = t
        elseif a.leap and t - a.leap > 0.6 then
            return "failed", "tower_rope_detach"
        end
    end
    if direction and not p.move(direction) then return "failed", "move_rejected" end
    return "running"
end

return M
