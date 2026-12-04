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
            if not index then return nil end
            sources[index] = true
        end
        local edges = {}
        for from, source in ipairs(graph.platforms) do
            edges[from] = {}
            for to, target in ipairs(graph.platforms) do
                if from ~= to and drops_to(source, target, graph.model) then edges[from][#edges[from] + 1] = to end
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

function M.find(ctx, world, graph, options)
    options = options or {}
    local character = world and world.character
    if
        not character
        or type(character.x) ~= "number"
        or type(character.y) ~= "number"
        or type(character.platform) ~= "number"
    then
        return nil, "platform_unknown"
    end
    if type(graph) ~= "table" or type(graph.platforms) ~= "table" or type(graph.model) ~= "table" then
        return nil, "terrain_unavailable"
    end

    local movement = ctx and ctx.game and ctx.game.character and ctx.game.character.movement or {}
    local speed, max_jump_height = tonumber(movement.max_speed), tonumber(movement.max_jump_height)
    local monsters, unlocated = {}, false
    for _, mob in ipairs(world.mobs or {}) do
        if mob.active ~= false and type(mob.x) == "number" and type(mob.y) == "number" then
            local platform = mob.platform or terrain.platform_at(graph, mob.x, mob.y, graph.model.stand_height)
            monsters[#monsters + 1] = { x = mob.x, y = mob.y, platform = platform }
            if not platform then unlocated = true end
        end
    end
    if #monsters == 0 then return nil, "not_wild" end

    local failed = options.failed or {}
    local preferred = options.preferred
    local defer_platform = preferred and preferred.kind == "rope" and options.allow_rope ~= false
    local platform_current, platform_targets, platform_target_data
    local function plan_platform()
        if not platform_targets or not next(platform_targets) then return end
        local path, _, selected = terrain.plan(graph, character.platform, nil, {
            blocked = options.blocked or {},
            speed = speed,
            max_jump_height = max_jump_height,
            target_platforms = platform_targets,
        })
        if path and selected then
            local target = platform_target_data[selected]
            return { kind = "platform", platform = selected, x = target.x, y = target.y, path = path }
        end
    end
    if not unlocated then
        local adjacency, reachable, queue = {}, {}, {}
        for from, source in ipairs(graph.platforms) do
            adjacency[from] = {}
            for to, target in ipairs(graph.platforms) do
                if from ~= to and drops_to(source, target, graph.model) then
                    adjacency[from][#adjacency[from] + 1] = to
                end
            end
        end
        for _, mob in ipairs(monsters) do
            if not reachable[mob.platform] then
                reachable[mob.platform] = true
                queue[#queue + 1] = mob.platform
            end
        end
        local cursor = 1
        while cursor <= #queue do
            local platform = queue[cursor]
            cursor = cursor + 1
            for _, target in ipairs(adjacency[platform] or {}) do
                if not reachable[target] then
                    reachable[target] = true
                    queue[#queue + 1] = target
                end
            end
        end
        if
            preferred
            and preferred.kind == "platform"
            and graph.platforms[preferred.platform]
            and not reachable[preferred.platform]
            and not failed["platform:" .. tostring(preferred.platform)]
        then
            return preferred
        end
        platform_targets, platform_target_data = {}, {}
        for index, platform in ipairs(graph.platforms) do
            local key = "platform:" .. tostring(index)
            if not reachable[index] and not failed[key] then
                local x = (platform.left + platform.right) / 2
                if index == character.platform then
                    platform_current = {
                        kind = "platform",
                        platform = index,
                        x = x,
                        y = height_at(platform, x),
                        path = {},
                    }
                else
                    platform_targets[index] = true
                    platform_target_data[index] = { x = x, y = height_at(platform, x) }
                end
            end
        end
        if not defer_platform then
            if platform_current then return platform_current end
            local target = plan_platform()
            if target then return target end
        end
    end
    if options.allow_rope == false then return nil, unlocated and "monster_unlocated" or "no_safe_platform" end

    local clearance = tonumber(options.rope_clearance) or math.min(60, graph.model.stand_height)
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
        if not failed[key] and exit_platform then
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
            local clear = target_y ~= nil and gap / 2 >= clearance
            if clear then
                for _, mob in ipairs(monsters) do
                    local dx, dy = mob.x - rope.x, mob.y - target_y
                    if dx * dx + dy * dy < clearance * clearance then
                        clear = false
                        break
                    end
                end
            end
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
    if preferred and preferred.kind == "rope" and rope_candidates[preferred.rope] then return preferred end
    if defer_platform then
        if platform_current then return platform_current end
        local platform = plan_platform()
        if platform then return platform end
    end
    if #rope_targets > 0 then
        local path, _, selected = terrain.plan(graph, character.platform, nil, {
            blocked = options.blocked or {},
            rope_targets = rope_targets,
            speed = speed,
            max_jump_height = max_jump_height,
        })
        local target = selected and rope_candidates[selected]
        if path and #path > 0 and target then
            target.kind, target.path = "rope", path
            return target
        end
    end
    return nil, unlocated and "monster_unlocated" or "no_refuge"
end

return M
