-- 仅计算地面怪可达性与绳段净空，不持有动作或选择行为模式。
local terrain = require("lib.terrain")
local M = {}

local function height_at(platform, x)
    x = math.max(platform.left, math.min(platform.right, x))
    for index = 1, #platform.segments, 4 do
        local left, right = platform.segments[index], platform.segments[index + 1]
        local y1, y2 = platform.segments[index + 2], platform.segments[index + 3]
        if x <= right then
            if right == left then return y1 end
            return y1 + (x - left) / (right - left) * (y2 - y1)
        end
    end
    local count = #platform.segments
    local left, right = platform.segments[count - 3], platform.segments[count - 2]
    local y1, y2 = platform.segments[count - 1], platform.segments[count]
    if right == left then return y1 end
    return y1 + (x - left) / (right - left) * (y2 - y1)
end
M.height_at = height_at

local function drops_to(source, target, model)
    local overlap_left = math.max(source.left, target.left)
    local overlap_right = math.min(source.right, target.right)
    if overlap_right > overlap_left then
        for _, x in ipairs({ source.left, source.right }) do
            if
                x >= target.left
                and x <= target.right
                and height_at(source, x) - height_at(target, x) < -model.drop_min
            then
                return true
            end
        end
        if overlap_right - overlap_left >= 10 then
            local x = (overlap_left + overlap_right) / 2
            return height_at(source, x) - height_at(target, x) < -model.drop_min
        end
        return false
    end
    local gap, source_x, target_x
    if source.right < target.left then
        gap, source_x, target_x = target.left - source.right, source.right - 8, target.left + 8
    elseif target.right < source.left then
        gap, source_x, target_x = source.left - target.right, source.left + 8, target.right - 8
    else
        gap, source_x, target_x = 0, source.right, target.left
    end
    return gap <= model.drop_max and height_at(source, source_x) - height_at(target, target_x) < -model.drop_min
end

-- 原生导航会省略终点过短、角色无法确认走完的接缝。怪物仍可能沿连续地面通过。
local function joins(a, b)
    return a.open_right and b.open_left and a.right == b.left and height_at(a, a.right) == height_at(b, b.left)
end

-- Lower ranks mean less exposure to ordinary ground monsters. Static analysis
-- is shared by ticks of the same immutable scene graph, not by different maps.
local ranked_graph, ground_edges, spawn_platforms, spawn_reachable

local function ground_reach(edges, sources)
    local reached, queue = {}, {}
    for index in pairs(sources) do reached[index], queue[#queue + 1] = true, index end
    local cursor = 1
    while cursor <= #queue do
        for _, to in ipairs(edges[queue[cursor]]) do
            if not reached[to] then reached[to], queue[#queue + 1] = true, to end
        end
        cursor = cursor + 1
    end
    return reached
end

function M.ranged_risk(graph, spawns, mobs)
    if not graph.model or type(spawns) ~= "table" or type(mobs) ~= "table" then return nil end
    local occupied = {}
    for _, mob in ipairs(mobs) do
        if mob.active ~= false and not (mob.hp_percent and mob.hp_percent <= 0)
            and not (mob.hp and mob.hp <= 0) then
            if not graph.platforms[mob.platform] then return nil end
            occupied[mob.platform] = true
        end
    end
    -- The native scene can expose a fresh Lua table for the same static data.
    if ranked_graph ~= graph then
        local sources = {}
        for _, spawn in ipairs(spawns) do
            local index = terrain.platform_at(graph, spawn.x, spawn.y, graph.model.stand_height)
            -- 地图里的出生坐标可以在站立高度以上。只接受地形中唯一对应的原始落脚点，
            -- 不扩大活怪的定位容差。两种定位均有效时，把两处都当成有风险。
            local mapped = graph.foothold_platform and graph.foothold_platform[spawn.foothold]
            local floor = mapped and graph.platforms[mapped]
            if floor and spawn.x >= floor.left and spawn.x <= floor.right then sources[mapped] = true
            elseif not index then return nil end
            if index then sources[index] = true end
        end
        local edges = {}
        for from, source in ipairs(graph.platforms) do
            edges[from] = {}
            for to, target in ipairs(graph.platforms) do
                if from ~= to and (joins(source, target) or joins(target, source) or drops_to(source, target, graph.model)) then
                    edges[from][#edges[from] + 1] = to
                end
            end
        end
        for _, kind in ipairs({"walk", "step"}) do
            local values = graph.candidates[kind] or {}
            for i = 1, #values, 5 do
                local from, to = values[i], values[i + 1]
                -- Native steps above the walk tolerance require a jump.
                if kind == "walk" or values[i + 4] <= 20 then edges[from][#edges[from] + 1] = to end
            end
        end
        ranked_graph, ground_edges, spawn_platforms, spawn_reachable = graph, edges, sources, ground_reach(edges, sources)
    end
    local reached, risk = ground_reach(ground_edges, occupied), {}
    for index in ipairs(graph.platforms) do
        if not occupied[index] then
            risk[index] = spawn_platforms[index] and 3 or (spawn_reachable[index] or reached[index]) and 2 or 1
        end
    end
    return risk
end

-- 怪物可能走到本层另一端。按可达地面的各段估算挤占范围，不把隔空能碰到的邻台再当作行走起点。
-- 选怪框只能提示体形；没有框时沿用避险净空，不把脚点当作完整碰撞框。
function M.contact_check(graph, risk, mobs, clearance)
    local ranges, occupied = {}, {}
    for _, mob in ipairs(mobs) do
        local r = mob.attack_rect
        if r then
            local size = ranges[mob.platform] or {width = clearance, height = clearance}
            size.width = math.max(size.width, mob.x - r.left + graph.model.wall_margin, r.right - mob.x + graph.model.wall_margin)
            size.height = math.max(size.height, mob.y - r.top)
            ranges[mob.platform] = size
            -- 跳起时本拍的框可能已经高于平台，不能只看沿平台移动的投影。
            occupied[#occupied + 1] = {left = r.left - graph.model.wall_margin, right = r.right + graph.model.wall_margin,
                top = r.top, bottom = r.bottom + graph.model.stand_height}
        end
    end
    for index, platform in ipairs(graph.platforms) do
        if risk[index] ~= 1 then
            local size, s = ranges[index], platform.segments
            local width, height = size and size.width or clearance, size and size.height or clearance
            for i = 1, #s, 4 do
                occupied[#occupied + 1] = {left = s[i] - width, right = s[i + 1] + width,
                    top = math.min(s[i + 2], s[i + 3]) - height,
                    bottom = math.max(s[i + 2], s[i + 3]) + graph.model.stand_height}
            end
        end
    end
    local function clear(left, right, top, bottom)
        for _, area in ipairs(occupied) do
            if left <= area.right and right >= area.left and top <= area.bottom and bottom >= area.top then return false end
        end
        return true
    end
    return function(platform, x, y)
        if not platform then return clear(x, x, y, y) end
        -- 导航只保证到达目标平台，不保证停在中点。
        local s = platform.segments
        for i = 1, #s, 4 do
            if not clear(s[i], s[i + 1], math.min(s[i + 2], s[i + 3]), math.max(s[i + 2], s[i + 3])) then return false end
        end
        return true
    end
end

function M.rope_clear(rope, monsters, clearance, x, y)
    if math.abs(y - rope.y1) < clearance or math.abs(y - rope.y2) < clearance then return false end
    for index = 2, #(rope.platforms or {}), 2 do
        if math.abs(rope.platforms[index] - y) < clearance then return false end
    end
    for _, mob in ipairs(monsters) do
        local dx, dy = mob.x - x, mob.y - y
        if dx * dx + dy * dy < clearance * clearance then return false end
    end
    return true
end

function M.rope_candidates(graph, monsters, clearance, failed, contact_clear)
    local rope_targets, rope_candidates = {}, {}
    for _, rope in ipairs(graph.ropes or {}) do
        local key = "rope:" .. tostring(rope.index)
        local top = math.min(rope.y1, rope.y2)
        local exit_platform
        for index = 1, #(rope.platforms or {}), 2 do
            if math.abs(rope.platforms[index + 1] - top) <= 10 then
                exit_platform = rope.platforms[index]
                break
            end
        end
        if not failed[key] and exit_platform and not (graph.blocked_ropes and graph.blocked_ropes[rope.index]) then
            local heights = { top, math.max(rope.y1, rope.y2) }
            for index = 2, #(rope.platforms or {}), 2 do
                heights[#heights + 1] = rope.platforms[index]
            end
            table.sort(heights)
            local target_y, gap
            for index = 1, #heights - 1 do
                local candidate_gap = heights[index + 1] - heights[index]
                if candidate_gap > (gap or 0) then
                    gap = candidate_gap
                    target_y = (heights[index + 1] + heights[index]) / 2
                end
            end
            local clear = target_y ~= nil and M.rope_clear(rope, monsters, clearance, rope.x, target_y)
            if clear and contact_clear then clear = contact_clear(nil, rope.x, target_y) end
            if clear then
                rope_targets[#rope_targets + 1] = { index = rope.index, y = target_y }
                rope_candidates[rope.index] = {
                    rope = rope.index,
                    x = rope.x,
                    y = target_y,
                    exit_platform = exit_platform,
                    exit_y = top,
                }
            end
        end
    end
    return rope_targets, rope_candidates
end

M.height_at = height_at
M.drops_to = drops_to
return M
