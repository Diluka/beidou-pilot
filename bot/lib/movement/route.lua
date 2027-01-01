-- 同图路径。静态边来自本端导航，窄台、禁下穿、走落等限制只作用于本次路径。
local terrain = require("lib.terrain")
local graph = require("lib.movement.graph")
local M = {}

function M.build(data, map, motion, policy)
    local g, reason = graph.build(data, map, policy and policy.refuge)
    if not g then return nil, reason end
    if not policy or not policy.dense then return g end
    g.policy = policy
    if policy.no_shortcuts then g.shortcuts = {} end
    local speed, height = motion.max_speed or 125, motion.max_jump_height or 77.00625
    g.motion = { speed = speed, jump = height }
    g.blocked = {}
    local model = {}
    for k, v in pairs(g.model) do
        model[k] = v
    end
    model.jump_rise = height
    g.model = model
    -- 连续 76、77 像素高的踏板会超出静态 75 像素候选；用角色跳高
    -- 提交重合区，交 terrain.plan 验证整个起跳区、顶点遮挡和真正能落脚的最高层。
    local jumps = {}
    for i, source in ipairs(g.platforms) do
        for j, target in ipairs(g.platforms) do
            local left = math.max(source.left, target.left)
            local right = math.min(source.right, target.right)
            local rise = source.segments[3] - target.segments[3]
            if policy.no_downjump and left <= right and rise < 0 then g.blocked[i .. ":" .. j .. ":downjump"] = true end
            -- 下方宽台完全包住短踏板时，原生走落候选也可能指向封闭的楼梯立面。
            -- 优先从脚下穿到宽台，净空、绳轴及禁下穿仍由原规划与执行器核实。
            if
                not policy.no_downjump
                and rise < 0
                and rise >= -model.drop_max
                and target.left < source.left
                and source.right < target.right
            then
                g.blocked[i .. ":" .. j .. ":drop"] = true
            end
            -- 连续短台只重合数像素，直接助跑容易越过起跳窗；
            -- 中间有宽踏板时按两次竖跳处理，由通用规划逐次核验净空。
            if rise > 0 and rise <= height and right - left < 16 and left <= right + 30 then
                for _, mid in ipairs(g.platforms) do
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
                -- 接壤但不等高的平台不能原地跳，须跨过接缝。
                local offset = left == right and (source.right == left and 8 or -8) or 0
                local n = #jumps
                jumps[n + 1], jumps[n + 2], jumps[n + 3], jumps[n + 4], jumps[n + 5] =
                    i, j, x - offset, x + offset, rise
            elseif left > right and rise >= -height - model.drop_max and rise <= height then
                -- 两翼相隔百余像素时先登上横跨两翼的宽台再下穿，不能用超距横跳作回程。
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

-- 对齐前按本拍头顶怪物选列。只挪动同一块水平重叠带内的竖跳；有其它可落脚层时保留原计划。
function M.clear_column(g, e, mobs)
    if e.kind ~= "jumpup" or e.x ~= e.destination then return end
    local a, b = g.platforms[e.from], g.platforms[e.to]
    local l, r = math.max(a.left, b.left), math.min(a.right, b.right)
    if r - l < 24 or not terrain.flat_strip(a, l, r) or not terrain.flat_strip(b, l, r) then return end
    local y = a.segments[3]
    local function clearance(x)
        local gap = math.huge
        for _, m in ipairs(mobs) do
            if m.active ~= false and m.x and m.y and m.y < y and m.y >= y - g.motion.jump - g.model.stand_height then
                gap = math.min(gap, math.abs(m.x - x))
            end
        end
        return gap
    end
    if clearance(e.x) > 40 then return end
    for i, p in ipairs(g.platforms) do
        if
            i ~= e.from
            and i ~= e.to
            and p.right >= l
            and p.left <= r
            and p.segments[3] >= y - g.motion.jump
            and p.segments[3] < y
        then
            return
        end
    end
    local x = clearance(l + 8) > clearance(r - 8) and l + 8 or r - 8
    if clearance(x) > clearance(e.x) then
        e.x, e.destination = x, x
    end
end

function M.plan(g, from, to, options)
    options.allow_overhead_drop, options.allow_walkoff_drop = true, true
    if not g.policy then return terrain.plan(g, from, to, options) end
    options.speed, options.max_jump_height = g.motion.speed, g.motion.jump
    options.blocked = g.blocked
    local source, target = g.platforms[from], g.platforms[to]
    local path, why = terrain.plan(g, from, to, options)
    if not path and why == "no_path" then
        -- 侧台离绳太远时走落，或先登上指定中转台。落地后从实际支撑重规划。
        for _, hint in ipairs(g.policy.walkoffs or {}) do
            if
                (not hint.min_x or source.left >= hint.min_x)
                and (not hint.max_x or source.right <= hint.max_x)
                and (not hint.min_y or source.segments[3] >= hint.min_y)
                and (not hint.max_y or source.segments[3] <= hint.max_y)
                and (not hint.target_y or target.segments[3] == hint.target_y)
            then
                if hint.via then
                    local middle = terrain.platform_at(g, hint.via.x, hint.via.y, 3)
                    if not middle then return nil, why end
                    if from ~= middle then
                        return M.plan(g, from, middle, { start_x = options.start_x, goal_x = hint.via.x })
                    end
                end
                if hint.side > 0 and source.open_right or hint.side < 0 and source.open_left then
                    return { { kind = "walkoff", from = from, to = to, side = hint.side } }
                end
                break
            end
        end
    end
    if not path then return nil, why end
    -- 连续绳节点每 40px 一个，压成一个攀爬段；仍用标准抓绳、攀爬和离绳动作。
    local route = {}
    for _, e in ipairs(path) do
        if e.kind == "rope_climb" then
            e.timeout = 45
            local previous = route[#route]
            if previous.kind == "rope_climb" then
                previous.to, previous.target_y, previous.rise = e.to, e.target_y, previous.rise + e.rise
            else
                route[#route + 1] = e
            end
        else
            if e.kind == "rope_leave" then
                if math.abs(e.destination - e.x) <= 8 then
                    e.axis_exit = e.rise > 0 and "down" or "up"
                    if route[#route].kind == "rope_climb" then table.remove(route) end
                    e.from = route[#route].to
                else
                    e.side_exit = true
                end
            end
            if e.kind == "rope_grab" then e.continuous = true end
            if e.kind == "rope_grab" and not e.directional_launch then
                -- 绳轴在平台外侧。直接走到 10px 抓绳范围才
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
                -- 缺口宽 49、升高 38 时普通移速的可用距离约 59，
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

return M
