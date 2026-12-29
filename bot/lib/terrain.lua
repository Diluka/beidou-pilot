local M = {}

-- Ordinary native motion; see docs/V17_MOTION_RULES.md (§4.3–4.5).
local NORMAL_GRAVITY, NORMAL_STEP_SECONDS = 2000, 0.03
local RUNUP_EDGE_INSET, RUNUP_WINDOW_BEFORE, RUNUP_MAX_DISTANCE = 8, 8, 100

local function finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function dense_array_length(values)
    if type(values) ~= "table" then return nil end
    local count, maximum = 0, 0
    for key in pairs(values) do
        if not finite_number(key) or key < 1 or key % 1 ~= 0 then return nil end
        count = count + 1
        if key > maximum then maximum = key end
    end
    if count ~= maximum then return nil end
    return maximum
end

local function invalid(field)
    return nil, "navigation_invalid:" .. field
end

function M.build(navigation)
    if navigation == nil then return nil, "navigation_unavailable" end
    if type(navigation) ~= "table" then return invalid("navigation") end

    local model = navigation.model
    if type(model) ~= "table" then return invalid("model") end
    for _, field in ipairs({
        "stand_height", "wall_margin", "min_platform_width", "jump_rise",
        "drop_min", "drop_max", "rope_grab",
    }) do
        if not finite_number(model[field]) then return invalid("model") end
    end

    local platforms = navigation.platforms
    local platform_count = dense_array_length(platforms)
    if platform_count == nil or platform_count == 0 then return invalid("platforms") end
    local platform_indexes = {}
    local foothold_platform, duplicate_footholds = {}, {}
    for index = 1, platform_count do
        local platform = platforms[index]
        local segments = type(platform) == "table" and platform.segments or nil
        local segment_count = dense_array_length(segments)
        if type(platform) ~= "table"
            or platform.index ~= index
            or not finite_number(platform.left)
            or not finite_number(platform.right)
            or platform.left > platform.right
            or type(platform.open_left) ~= "boolean"
            or type(platform.open_right) ~= "boolean"
            or segment_count == nil
            or segment_count == 0
            or segment_count % 4 ~= 0 then
            return invalid("platforms")
        end
        for segment_index = 1, segment_count, 4 do
            local left, right, y1, y2 = segments[segment_index], segments[segment_index + 1],
                segments[segment_index + 2], segments[segment_index + 3]
            if not finite_number(left) or not finite_number(right)
                or not finite_number(y1) or not finite_number(y2) or left > right then
                return invalid("platforms")
            end
        end
        local ids = platform.foothold_ids
        local id_count = dense_array_length(ids)
        if id_count and id_count <= segment_count / 4 then
            for id_index = 1, id_count do
                local id = ids[id_index]
                -- Keep only exact positive IDs; a repeated ID has no unique owner.
                if finite_number(id) and id >= 1 and id <= 9007199254740991 and id % 1 == 0 then
                    if foothold_platform[id] then
                        foothold_platform[id], duplicate_footholds[id] = nil, true
                    elseif not duplicate_footholds[id] then
                        foothold_platform[id] = index
                    end
                end
            end
        end
        platform_indexes[index] = true
    end

    local terrain_left, terrain_right = navigation.terrain_left, navigation.terrain_right
    if not finite_number(terrain_left) or not finite_number(terrain_right) or terrain_left > terrain_right then
        return invalid("terrain_bounds")
    end
    local walls = navigation.walls
    local wall_count = dense_array_length(walls)
    if wall_count == nil or wall_count % 3 ~= 0 then return invalid("walls") end
    for index = 1, wall_count do
        if not finite_number(walls[index]) then return invalid("walls") end
    end

    local ropes = navigation.ropes
    local rope_count = dense_array_length(ropes)
    if rope_count == nil then return invalid("ropes") end
    local rope_indexes = {}
    for index = 1, rope_count do
        local rope = ropes[index]
        if type(rope) ~= "table" or not finite_number(rope.index)
            or rope.index < 1 or rope.index % 1 ~= 0 or rope_indexes[rope.index]
            or not finite_number(rope.x) or not finite_number(rope.y1) or not finite_number(rope.y2) then
            return invalid("ropes")
        end
        local rope_platforms = rope.platforms
        local rope_platform_count = dense_array_length(rope_platforms)
        if rope_platform_count == nil or rope_platform_count % 2 ~= 0 then return invalid("ropes") end
        for pair_index = 1, rope_platform_count, 2 do
            local platform_index, y = rope_platforms[pair_index], rope_platforms[pair_index + 1]
            if not finite_number(platform_index) or platform_index % 1 ~= 0
                or not platform_indexes[platform_index] or not finite_number(y) then
                return invalid("ropes")
            end
        end
        rope_indexes[rope.index] = true
    end

    local candidates = navigation.candidates
    if type(candidates) ~= "table" then return invalid("candidates") end
    for kind, tuple_size in pairs({walk = 5, step = 5, jumpup = 5, drop = 5, rope = 6}) do
        local values = candidates[kind]
        local candidate_count = dense_array_length(values)
        if candidate_count == nil or candidate_count % tuple_size ~= 0 then return invalid("candidates") end
        for index = 1, candidate_count do
            if not finite_number(values[index]) then return invalid("candidates") end
        end
        for index = 1, candidate_count, tuple_size do
            local from, to = values[index], values[index + 1]
            if from % 1 ~= 0 or to % 1 ~= 0 or not platform_indexes[from] or not platform_indexes[to] then
                return invalid("candidates")
            end
            if kind == "rope" then
                local rope_index = values[index + 5]
                if rope_index % 1 ~= 0 or not rope_indexes[rope_index] then return invalid("candidates") end
            end
        end
    end

    -- Rope nodes turn each rope into a vertical channel sampled at 40px, with
    -- both ends and the layers where a platform touches the rope as anchors.
    local rope_nodes = {}
    for _, rope in ipairs(ropes) do
        local low, high = math.min(rope.y1, rope.y2), math.max(rope.y1, rope.y2)
        local heights = {low, high}
        for pair_index = 1, #rope.platforms, 2 do
            heights[#heights + 1] = math.max(low, math.min(high, rope.platforms[pair_index + 1]))
        end
        local sampled = low + 40
        while sampled < high do
            heights[#heights + 1] = sampled
            sampled = sampled + 40
        end
        table.sort(heights)
        local previous
        for _, height in ipairs(heights) do
            if previous == nil or height - previous > 0.001 then
                rope_nodes[#rope_nodes + 1] = {
                    node = platform_count + #rope_nodes + 1,
                    rope = rope.index,
                    y = height,
                }
                previous = height
            end
        end
    end

    return {
        navigation = navigation,
        platforms = platforms,
        foothold_platform = foothold_platform,
        walls = walls,
        ropes = ropes,
        rope_nodes = rope_nodes,
        candidates = candidates,
        model = model,
        terrain_left = terrain_left,
        terrain_right = terrain_right,
    }
end

local function platform_match(graph, x, y, tolerance, details)
    if type(graph) ~= "table" or type(graph.platforms) ~= "table"
        or not finite_number(x) or not finite_number(y)
        or not finite_number(tolerance) or tolerance < 0 then
        return nil
    end

    local best_index, best_distance, best_height, best_segment
    local candidates = details and {} or nil
    for platform_index, platform in ipairs(graph.platforms) do
        if x >= platform.left and x <= platform.right then
            local matched_distance, matched_height, matched_segment
            for segment_index = 1, #platform.segments, 4 do
                local left, right, y1, y2 = platform.segments[segment_index], platform.segments[segment_index + 1],
                    platform.segments[segment_index + 2], platform.segments[segment_index + 3]
                if x >= left and x <= right then
                    local height
                    if left == right then
                        if y1 == y2 then height = y1 end
                    else
                        height = y1 + (x - left) / (right - left) * (y2 - y1)
                    end
                    if height ~= nil then
                        local distance = math.abs(y - height)
                        if distance <= tolerance and (matched_distance == nil or distance < matched_distance
                            or (distance == matched_distance and segment_index < matched_segment)) then
                            matched_distance, matched_height, matched_segment = distance, height, segment_index
                        end
                    end
                end
            end
            if matched_distance ~= nil then
                if details then
                    candidates[#candidates + 1] = {index = platform_index, distance = matched_distance,
                        height = matched_height, segment_index = matched_segment}
                end
                if best_distance == nil or matched_distance < best_distance
                    or (matched_distance == best_distance and platform_index < best_index) then
                    best_index, best_distance, best_height, best_segment =
                        platform_index, matched_distance, matched_height, matched_segment
                end
            end
        end
    end
    if best_index == nil or not details then return best_index end
    table.sort(candidates, function(left, right)
        if left.distance ~= right.distance then return left.distance < right.distance end
        return left.index < right.index
    end)
    return best_index, {index = best_index, distance = best_distance, height = best_height,
        segment_index = best_segment, tolerance = tolerance, ambiguous = #candidates > 1,
        candidates = candidates}
end

function M.platform_at(graph, x, y, tolerance, ...)
    local details = ...
    return platform_match(graph, x, y, tolerance, details == true)
end

-- Height envelope of the segments that intersect a possible launch/landing strip.
local function height_range(platform, left, right, require_floor)
    if right < platform.left or platform.right < left then return nil end
    local low, high, covered = nil, nil, left
    local segments = platform.segments -- native segments are ordered left to right
    if #segments == 4 and segments[3] == segments[4] and segments[1] <= left and right <= segments[2] then
        return segments[3], segments[3]
    end
    for i = 1, #segments, 4 do
        local a, b, y, end_y = segments[i], segments[i + 1], segments[i + 2], segments[i + 3]
        if a > right then break end
        if b >= left and (a < b or y == end_y) then
            if require_floor and a > covered then return nil end
            covered = math.max(covered, b)
            local slope = a < b and (end_y - y) / (b - a) or 0
            local y1 = y + (math.max(left, a) - a) * slope
            local y2 = y + (math.min(right, b) - a) * slope
            low, high = math.min(low or y1, y1, y2), math.max(high or y1, y1, y2)
        end
    end
    if require_floor and covered < right then return nil end
    return low, high
end

-- Intersect the interaction circle with each platform's actual floor, then
-- retain points whose entire final-walk tolerance stays on that floor in range.
function M.approach_points(graph, x, y, radius, walk_tolerance)
    local points, radius2 = {}, radius * radius
    for index, platform in ipairs(graph.platforms) do
        local first, last, best
        local function keep_interval()
            if not first or last - first < 2 * walk_tolerance then return end
            local px = math.max(first + walk_tolerance, math.min(x, last - walk_tolerance))
            local py = height_range(platform, px, px)
            local distance = (px - x)^2 + (py - y)^2
            if not best or distance < best then
                points[index], best = {x=px,y=py,platform=index}, distance
            end
        end
        local segments = platform.segments
        for i = 1, #segments, 4 do
            local left, right, y1, y2 = segments[i], segments[i+1], segments[i+2], segments[i+3]
            if right > left then
                local slope = (y2 - y1) / (right - left)
                local norm2 = 1 + slope * slope
                local projection = ((x - left) + slope * (y - y1)) / norm2
                local remaining = radius2 - (left + projection - x)^2 - (y1 + slope * projection - y)^2
                if remaining >= 0 then
                    local extent = math.sqrt(remaining / norm2)
                    local low, high = math.max(left, left + projection - extent), math.min(right, left + projection + extent)
                    if low <= high then
                        if last and low <= last then
                            last = math.max(last, high)
                        else
                            keep_interval()
                            first, last = low, high
                        end
                    end
                end
            end
        end
        keep_interval()
    end
    return points
end

-- Intersect the ordinary portal window with real floor segments, preferring
-- a point inside the platform rather than the unsupported portal centre line.
function M.portal_stands(graph, x, y)
    local points = {}
    local left, right, top, bottom = x - 24.5, x + 24.5, y - 99.5, y + 24.5
    for index, platform in ipairs(graph.platforms) do
        if platform.left <= right and platform.right >= left then
            local inset = math.min(3, (platform.right - platform.left) / 2)
            local preferred = math.max(platform.left + inset, math.min(x, platform.right - inset))
            local segments, point = platform.segments, nil
            for i = 1, #segments, 4 do
                local a, b, y1, y2 = segments[i], segments[i+1], segments[i+2], segments[i+3]
                local lo, hi = math.max(left, a), math.min(right, b)
                if lo <= hi and b > a and math.max(y1, y2) >= top and math.min(y1, y2) <= bottom then
                    local slope = (y2 - y1) / (b - a)
                    if slope ~= 0 then
                        local at_top, at_bottom = a + (top - y1) / slope, a + (bottom - y1) / slope
                        lo, hi = math.max(lo, math.min(at_top, at_bottom)), math.min(hi, math.max(at_top, at_bottom))
                    end
                    if lo <= hi then
                        local px = math.max(lo, math.min(preferred, hi))
                        local score = (px - x)^2 + (y1 + (px - a) * slope - y)^2
                        if not point or score < point.score then point = {x=px,index=index,score=score} end
                    end
                end
            end
            if point then points[#points + 1] = point end
        end
    end
    table.sort(points, function(a, b)
        if a.score == b.score then return a.index < b.index end
        return a.score < b.score
    end)
    return points
end

local function vertical_launch(platforms, from, to, probe, max_rise, apex)
    local source, target = platforms[from], platforms[to]
    -- move aligns to within 8px. Check the whole strip, not just its midpoint.
    local tolerance = 8
    local left = math.max(source.left, target.left) + tolerance
    local right = math.min(source.right, target.right) - tolerance
    if left > right then return nil end
    for _, x in ipairs({probe, left, right}) do
        if left <= x and x <= right then
            local lo, hi = x - tolerance, x + tolerance
            local top, bottom = height_range(source, lo, hi, true)
            local target_top, target_bottom = height_range(target, lo, hi, true)
            if top and target_top and bottom - target_top <= max_rise and target_bottom < top then
                local clear = true
                for i, p in ipairs(platforms) do
                    if i ~= from and i ~= to then
                        local near, far = height_range(p, lo, hi)
                        if near and near <= target_bottom and far >= top - apex then
                            clear = false
                            break
                        end
                    end
                end
                if clear then
                    return x, height_range(source, x, x) - height_range(target, x, x)
                end
            end
        end
    end
end

local function support_corridor(platform, x)
    local left, right
    for index = 1, #(platform.segments or {}), 4 do
        local a, b = platform.segments[index], platform.segments[index + 1]
        if finite_number(a) and finite_number(b) and a <= x and x <= b then
            left, right = a, b
            break
        end
    end
    if not left then return nil end
    local changed = true
    while changed do
        changed = false
        for index = 1, #platform.segments, 4 do
            local a, b = platform.segments[index], platform.segments[index + 1]
            if finite_number(a) and finite_number(b) and a <= right and b >= left then
                local expanded_left, expanded_right = math.min(left, a), math.max(right, b)
                if expanded_left ~= left or expanded_right ~= right then
                    left, right, changed = expanded_left, expanded_right, true
                end
            end
        end
    end
    return left, right
end

local function directional_launch(source, target, from, to, x, destination, rise, walls, speed, max_jump_height, mode)
    if not finite_number(x) or not finite_number(destination) or x == destination then return nil end
    local sign = destination > x and 1 or -1
    local launch_x = x
    local left, right = support_corridor(source, launch_x)
    local source_y=height_range(source,x,x,true)
    local target_y=target and height_range(target,destination,destination,true) or nil
    local contract = {
        mode=mode,
        source={platform=from,x=x,y=source_y,left=source.left,right=source.right},
        target={platform=target and to or nil,node=to,x=destination,y=target_y,
            left=target and target.left or nil,right=target and target.right or nil},
        sign=sign,
        direction=sign > 0 and "right" or "left",
        model_speed=speed,
        model_jump_height=max_jump_height,
    }
    if not left then contract.unavailable="launch_unsupported"; return contract end

    if (mode == "jumpup" or mode == "horizontal_jump") and target and rise >= 40 then
        local overlap = sign > 0 and source.right - target.left or target.right - source.left
        local adjacent = mode == "jumpup" and math.abs(overlap) <= 2 or overlap > 0 and overlap < 2 * RUNUP_EDGE_INSET
        if adjacent then
            if not finite_number(speed) or speed <= 0 or not finite_number(max_jump_height)
                or max_jump_height <= rise then
                contract.unavailable = "launch_model_unavailable"
                return contract
            end
            local source_y = height_range(source, x, x)
            local boundary = sign > 0 and target.left or target.right
            for index = 1, #walls, 3 do
                local wall_x, top, bottom = walls[index], walls[index + 1], walls[index + 2]
                if (wall_x-x)*sign >= 0 and (wall_x-boundary)*sign <= 0
                    and source_y and top <= source_y and bottom >= source_y-rise then
                    boundary = wall_x
                end
            end
            local ascent = 0.2775 * (1 - math.sqrt(1 - rise / max_jump_height))
            contract.wall_x = boundary
            contract.lead = speed * (ascent + 0.06)
            launch_x = boundary - sign * contract.lead
            left, right = support_corridor(source, launch_x)
            if not left then contract.unavailable="insufficient_launch_space"; return contract end
        end
    end

    local safe_left, safe_right = left + RUNUP_EDGE_INSET, right - RUNUP_EDGE_INSET
    if safe_left > safe_right then contract.unavailable="insufficient_space"; return contract end
    launch_x = math.max(safe_left, math.min(safe_right, launch_x))
    local available = sign > 0 and launch_x - safe_left or safe_right - launch_x
    contract.launch_x, contract.corridor_left, contract.corridor_right = launch_x, left, right
    contract.available_distance = available
    if available < 12 then contract.unavailable="insufficient_space"; return contract end
    contract.runup_distance = math.min(RUNUP_MAX_DISTANCE, available)
    contract.start_x = launch_x - sign * contract.runup_distance
    contract.min_speed = finite_number(speed) and speed > 0 and 0.8 * speed or 40
    contract.window_before, contract.window_after = RUNUP_WINDOW_BEFORE, 4
    return contract
end

local function native_directional_fall(graph,from,to,x,destination,fall,max_jump_height,options)
    local platforms, walls, model = graph.platforms, graph.walls or {}, graph.model
    local source,target=platforms[from],platforms[to]
    local separated=source.right<=target.left or target.right<=source.left
    local gap=math.max(target.left-source.right,source.left-target.right,0)
    if not separated or gap>model.wall_margin
        or fall<=model.drop_max
        or x==destination or math.abs(destination-x)>max_jump_height+model.stand_height then return nil end
    local source_y=height_range(source,x,x,true)
    local target_y=height_range(target,destination,destination,true)
    if not source_y or not target_y or target_y<=source_y
        or math.abs(target_y-source_y-fall)>0.001 then return nil end
    local left,right=math.min(x,destination),math.max(x,destination)
    local apex_y=source_y-max_jump_height
    local carry = fall > model.drop_max + max_jump_height + model.stand_height
    local sign = destination > x and 1 or -1
    local lip = sign > 0 and target.left or target.right
    if carry then
        -- 超出旧短跳范围时，只允许新版执行体按实速助跑、全程同向飞到宽平地。
        -- 原生 destination 是近唇内的引导点，不能用它代替最远落脚点。
        local speed, height = options.speed, options.max_jump_height
        if not graph.supported_edges or not options.current_attributes or not finite_number(speed) or speed <= 0
            or not finite_number(height) or height <= 0 then return nil end
        local edge = sign > 0 and source.right or source.left
        if (edge - x) * sign ~= RUNUP_EDGE_INSET or not (sign > 0 and source.open_right or sign < 0 and source.open_left) then
            return nil
        end
        local back = x - sign * RUNUP_WINDOW_BEFORE
        local low, high = height_range(source, math.min(back, edge), math.max(back, edge), true)
        if low ~= source_y or high ~= source_y then return nil end
        -- 最早起跳、最低合格速度也须在降回源高度前越过两侧台沿。
        local apex = math.sqrt(2 * height / NORMAL_GRAVITY)
        if 0.8 * speed * (2 * apex - NORMAL_STEP_SECONDS) < (lip - back) * sign + RUNUP_EDGE_INSET then return nil end
        -- V17 §4.3–4.5：脱地取整最多抬高 2px；从顶点加速到终速后匀速下降。
        local terminal = 670
        local descent = height + 2 + fall
        local accelerated = math.min(descent, terminal * terminal / (2 * NORMAL_GRAVITY))
        local flight = apex + math.sqrt(2 * accelerated / NORMAL_GRAVITY) + (descent - accelerated) / terminal
        if flight + NORMAL_STEP_SECONDS >= 6 then return nil end -- movement 的飞行期限
        local far = edge + sign * speed * (flight + NORMAL_STEP_SECONDS)
        local stop = far + sign * (RUNUP_EDGE_INSET + speed * speed / (2 * 800))
        low, high = height_range(target, math.min(lip, stop), math.max(lip, stop), true)
        if low ~= target_y or high ~= target_y then return nil end
        left, right = math.min(back, far), math.max(back, far)
        apex_y = source_y - height - 2
    end
    for index,platform in ipairs(platforms) do
        if index~=from and index~=to then
            local top,bottom=height_range(platform,left,right)
            if top and top<=target_y and bottom>=apex_y then return nil end
        end
    end
    for index=1,#walls,3 do
        local wall_x,top,bottom=walls[index],walls[index+1],walls[index+2]
        if carry and wall_x >= left and wall_x <= right then
            -- 在近唇之前已保证脚点高于源台；近唇之后不能有截住下降段的墙。
            local floor = (wall_x - lip) * sign <= 0 and source_y or target_y
            if top < floor and bottom >= apex_y - model.stand_height then return nil end
        elseif wall_x>left and wall_x<right then
            local can_clear_above=math.max(0,source_y-top)<=max_jump_height
            local can_pass_below=source_y-model.stand_height>=bottom
            if not can_clear_above and not can_pass_below then return nil end
        end
    end
    return source_y-target_y, carry
end

local function horizontal_launch(source, target, from, to, platforms, walls, model, max_rise, apex_time, speed, check_gap)
    local source_width = source.right - source.left
    local target_width = target.right - target.left
    local margin = math.min(8, source_width / 4, target_width / 4)
    -- 两侧各退一个落脚余量后，窄重叠与小缺口一样要斜跳。起跳点留在上层侧壁外。
    local overlap = math.min(source.right - target.left, target.right - source.left)
    if overlap == 0 or overlap >= 2 * margin then return nil end
    local rightward = source.right < target.right
    local launch = rightward and math.min(source.right, target.left) - margin
        or math.max(source.left, target.right) + margin
    local destination = rightward and target.left + margin or target.right - margin
    -- Bound the horizontal span by the jump envelope plus the actor's height.
    if math.abs(destination - launch) > max_rise + model.stand_height then return nil end

    local source_edge = rightward and source.right or source.left
    local target_edge = rightward and target.left or target.right
    if not height_range(source, math.min(launch, source_edge), math.max(launch, source_edge), true)
        or not height_range(target, math.min(destination, target_edge), math.max(destination, target_edge), true) then
        return nil
    end
    local source_y = height_range(source, launch, launch)
    local target_y = height_range(target, destination, destination)
    if not source_y or not target_y then return nil end
    local rise = source_y - target_y
    if overlap > 0 and rise <= 0 then return nil end
    if rise > max_rise or rise < -(model.drop_max + max_rise) then return nil end

    local gap = math.max(0, -overlap)
    local beyond_reference
    if (check_gap or rise > 0) and gap > speed * (apex_time + NORMAL_STEP_SECONDS) then
        -- Best case: start at the source lip with the highest possible launch
        -- in the existing command window.
        local behind = rightward and -1 or 1
        local back = source_edge + behind * (RUNUP_EDGE_INSET + RUNUP_WINDOW_BEFORE)
        local launch_left, launch_right = math.min(back, source_edge), math.max(back, source_edge)
        local best_y = height_range(source, launch_left, launch_right)
        local _, lowest_target = height_range(target, target.left, target.right)
        -- Native detachment floors y - 1. Give it the full 2px gain and
        -- compare against the target's lowest foothold.
        local best_rise = best_y - 2 - lowest_target
        if check_gap or best_rise > 0 then
            -- Keep speed carried from any slope along the final runup, not
            -- just the foothold at the lip.
            local runup_start = source_edge + behind * (RUNUP_EDGE_INSET + RUNUP_MAX_DISTANCE)
            local runup_left, runup_right = math.min(runup_start, source_edge), math.max(runup_start, source_edge)
            local max_slope_boost = 0
            for i = 1, #source.segments, 4 do
                local a, b, y1, y2 = source.segments[i], source.segments[i+1],
                    source.segments[i+2], source.segments[i+3]
                if a < b and a <= runup_right and b >= runup_left then
                    local dx, dy = b-a, y2-y1
                    max_slope_boost = math.max(max_slope_boost, dy*dy/(dx*dx+dy*dy))
                end
            end
            local descent_time = apex_time + math.sqrt(math.max(0, apex_time * apex_time
                - 2 * best_rise / NORMAL_GRAVITY))
            -- 助跑在边缘内侧起跳。把起跳余量也算入需跨越的距离，仍保留一拍宽限和兜底路线。
            beyond_reference = gap + RUNUP_EDGE_INSET > speed * (1 + max_slope_boost) * (descent_time + NORMAL_STEP_SECONDS)
        end
    end

    local apex_y = source_y - max_rise
    local left, right = math.min(launch, destination), math.max(launch, destination)
    for index, platform in ipairs(platforms) do
        if index ~= from and index ~= to then
            local near, far = height_range(platform, left, right)
            if near and near <= target_y and far >= apex_y then return nil end
        end
    end
    for index = 1, #walls, 3 do
        local x, top, bottom = walls[index], walls[index + 1], walls[index + 2]
        if x > left and x < right then
            local can_clear_above = math.max(0, source_y - top) <= max_rise
            local can_pass_below = math.min(source_y, target_y) - model.stand_height >= bottom
            if not can_clear_above and not can_pass_below then return nil end
        end
    end
    return launch, destination, rise, beyond_reference
end

local function plan(graph, from_index, to_index, options, all_landings)
    if type(graph) ~= "table" or type(graph.model) ~= "table"
        or not finite_number(graph.model.jump_rise)
        or not finite_number(graph.model.drop_min)
        or not finite_number(graph.model.drop_max)
        or not finite_number(graph.model.rope_grab) then
        return nil, "model_unavailable"
    end

    local platforms, candidates = graph.platforms, graph.candidates
    if type(platforms) ~= "table" or type(candidates) ~= "table" then
        return nil, "model_unavailable"
    end
    local platform_count = #platforms
    local function valid_platform(index)
        return finite_number(index) and index % 1 == 0 and index >= 1 and index <= platform_count
    end
    options = type(options) == "table" and options or {}
    local target_platforms, best_rank
    if options.target_platforms ~= nil then
        if type(options.target_platforms) ~= "table"
            or options.rope_target ~= nil or options.rope_targets ~= nil then
            return nil, "invalid_platform"
        end
        target_platforms = {}
        -- Boolean targets are equal; positive numeric ranks prefer lower tiers
        -- before route cost, without rebuilding the movement graph for each tier.
        for index, selected in pairs(options.target_platforms) do
            local rank = selected == true and 1 or selected
            if finite_number(rank) and rank > 0 and valid_platform(index) then
                target_platforms[index] = rank
                best_rank = math.min(best_rank or rank, rank)
            end
        end
        if next(target_platforms) == nil then return nil, "invalid_platform" end
    end
    if options.rope_target ~= nil and options.rope_targets ~= nil then return nil, "rope_target_invalid" end
    local requested_rope_targets = options.rope_target and {options.rope_target} or options.rope_targets
    local rope_targets, rope_target_by_node
    if requested_rope_targets ~= nil then
        if type(requested_rope_targets) ~= "table" then return nil, "rope_target_invalid" end
        rope_targets, rope_target_by_node = {}, {}
        local next_node = platform_count + #(graph.rope_nodes or {})
        for _, requested in ipairs(requested_rope_targets) do
            if type(requested) ~= "table" or not finite_number(requested.index) or not finite_number(requested.y) then
                return nil, "rope_target_invalid"
            end
            local matched
            for _, rope in ipairs(graph.ropes or {}) do
                if rope.index == requested.index and requested.y >= math.min(rope.y1, rope.y2)
                    and requested.y <= math.max(rope.y1, rope.y2) then matched = rope; break end
            end
            if not matched then return nil, "rope_target_invalid" end
            next_node = next_node + 1
            local target = {rope = matched, index = matched.index, y = requested.y, node = next_node}
            rope_targets[#rope_targets + 1] = target
            rope_target_by_node[next_node] = target
        end
        if #rope_targets == 0 then return nil, "rope_target_invalid" end
        to_index = rope_targets[1].node
    end
    if not all_landings and (not valid_platform(from_index)
        or (not rope_targets and not target_platforms and not valid_platform(to_index))) then
        return nil, "invalid_platform"
    end
    if target_platforms and target_platforms[from_index] == best_rank then return {}, "same_platform", from_index end
    -- 新版有门的场景需比较同台直走与经其他平台返回的路径。端点搜索会按每个
    -- 实际落点计算走到下一动作的时间，绳边不能再提前计入起点的步行距离。
    local scene_endpoints = graph.portals and #graph.shortcuts > 0 and type(options.goal_x) == "table"
    if not all_landings and from_index == to_index and not scene_endpoints then return {}, "same_platform" end
    local speed = finite_number(options.speed) and options.speed > 0 and options.speed or 100
    local max_jump_height = finite_number(options.max_jump_height) and options.max_jump_height
        or graph.model.jump_rise
    -- 旧的共享调用方沿用保守遮挡判定；movement 请求落到另一平台时，头顶平台
    -- 不在下落走廊内，不能据此封死向下跳。
    local allow_overhead_drop = options.allow_overhead_drop == true
    local blocked = type(options.blocked) == "table" and options.blocked or {}
    local has_kind_blocks = false
    -- 一次解析禁边；不要在每一对平台上拼两种字符串。15 和 15.0 是同一个节点。
    local blocked_pairs = {}
    for key in pairs(blocked) do
        local from, to = tostring(key):match("^([%d.]+):([%d.]+)$")
        from, to = tonumber(from), tonumber(to)
        if from and to then
            blocked_pairs[from] = blocked_pairs[from] or {}
            blocked_pairs[from][to] = true
        else
            has_kind_blocks = true
        end
    end
    local function edge_blocked(from, to)
        return blocked_pairs[from] and blocked_pairs[from][to]
    end
    local effective_speed = math.max(1, speed)
    local model = graph.model
    local walls = type(graph.walls) == "table" and graph.walls or {}
    local platform_x = {}
    for index, platform in ipairs(platforms) do
        platform_x[index] = (platform.left + platform.right) / 2
    end

    local adjacency, edges, shortcut_costs = {}, {}, {}
    local beyond_reference_edges = {}
    local edge_kinds = {"walk", "step", "jumpup", "drop", "rope"}
    local tuple_sizes = {walk = 5, step = 5, jumpup = 5, drop = 5, rope = 6}
    for _, kind in ipairs(edge_kinds) do
        local values, tuple_size = candidates[kind], tuple_sizes[kind]
        if type(values) == "table" then
            for offset = 1, #values, tuple_size do
                local from, to = values[offset], values[offset + 1]
                local x, destination, rise = values[offset + 2], values[offset + 3], values[offset + 4]
                local rope_index = kind == "rope" and values[offset + 5] or nil
                local planned_kind, carry = kind
                local valid = valid_platform(from) and valid_platform(to)
                    and finite_number(x) and finite_number(destination) and finite_number(rise)
                    and not edge_blocked(from, to)
                -- The step executor only walks and verifies landing with the same 20px tolerance used by move.lua.
                -- Higher native "step" candidates require the jump executor or they walk off the source platform.
                if valid and kind == "step" and rise > 20 then planned_kind = "jumpup" end
                if valid and planned_kind == "step" then
                    -- 跨间隙的候选可能刚好从墙端开始。步行不能穿过封闭台沿；不改相连台阶和跳跃边。
                    local source, target = platforms[from], platforms[to]
                    if target.right < source.left and not source.open_left
                        or target.left > source.right and not source.open_right then valid = false end
                end
                if valid then
                    if planned_kind == "jumpup" then
                        local max_rise = math.min(model.jump_rise, max_jump_height)
                        valid = rise <= max_rise
                        if valid and x == destination then
                            x, rise = vertical_launch(platforms, from, to, x, max_rise, max_jump_height)
                            valid, destination = x ~= nil, x
                        end
                    elseif planned_kind == "drop" then
                        if rise > model.drop_max then
                            local directional_rise
                            directional_rise, carry = native_directional_fall(graph, from, to, x, destination, rise,
                                math.min(model.jump_rise, max_jump_height), options)
                            if directional_rise then
                                planned_kind,rise="horizontal_jump",directional_rise
                            else
                                valid=false
                            end
                        else
                            valid = rise >= model.drop_min
                            if valid then
                                local source_y = height_range(platforms[from], x, x)
                                local target_y = height_range(platforms[to], destination, destination)
                                local left, right = math.min(x, destination), math.max(x, destination)
                                if not source_y or not target_y or target_y <= source_y then
                                    valid = false
                                else
                                    for index, platform in ipairs(platforms) do
                                        if index ~= from and index ~= to then
                                            local top, bottom = height_range(platform, left, right)
                                            if top and bottom > source_y and top < target_y then
                                                valid = false
                                                break
                                            end
                                        end
                                    end
                                end
                            end
                        end
                        if valid and planned_kind=="drop" and options.drop_policy == "conservative"
                            and (platforms[from].right < platforms[to].left or platforms[to].right < platforms[from].left) then
                            valid = false
                            local rejected = options.drop_rejections
                            if rejected then
                                rejected.count = (rejected.count or 0) + 1
                                rejected.first = rejected.first or {kind = "drop", from = from, to = to,
                                    x = x, destination = destination, rise = rise}
                            end
                        end
                    elseif planned_kind == "rope" then
                        valid = rise ~= 0
                    end
                end
                local launch
                if valid and (planned_kind == "jumpup" or planned_kind == "horizontal_jump") and x ~= destination then
                    launch = directional_launch(platforms[from], platforms[to], from, to, x, destination,
                        rise, walls, speed, math.min(model.jump_rise, max_jump_height), planned_kind)
                    -- The mover cannot start a directional jump with a rejected runup contract.
                    valid = not launch.unavailable
                    if carry then launch.carry = true end
                end
                if valid then
                    local dx = math.abs(platform_x[to] - platform_x[from])
                    if platforms[from].right==platforms[to].left
                        or platforms[to].right==platforms[from].left then
                        dx=math.abs(destination-x)
                    end
                    local cost
                    if planned_kind == "walk" then
                        cost = dx / effective_speed
                    elseif planned_kind == "step" then
                        cost = 0.05 + dx / effective_speed
                    elseif planned_kind == "jumpup" then
                        cost = 0.6 + dx / effective_speed
                    elseif planned_kind == "horizontal_jump" then
                        -- A promoted deep native fall is a last-resort connectivity edge;
                        -- never replace an ordinary proven route merely because its span is short.
                        cost = (kind=="drop" and 1000 or 0)+0.8
                            +math.abs(destination-x)/effective_speed+math.abs(rise)/100
                    elseif planned_kind == "drop" then
                        cost = 0.4 + dx / effective_speed
                    else
                        cost = 0.8 + math.abs(rise) / 100
                        -- 调用方提供实际起点/终点时，绳边要计入走到绳所在 x 的距离；
                        -- 否则只按平台中心计费会让同一平台上的多条绳全部同价。
                        if not scene_endpoints and from == from_index and finite_number(options.start_x) then
                            cost = cost + math.abs(x - options.start_x) / effective_speed
                        end
                        if to == to_index and finite_number(options.goal_x) then
                            cost = cost + math.abs(destination - options.goal_x) / effective_speed
                        end
                    end
                    local provenance = "native_" .. kind
                    if kind == "step" and planned_kind == "jumpup" then
                        provenance = "native_step_promoted"
                    elseif kind=="drop" and planned_kind=="horizontal_jump" then
                        provenance="native_drop_promoted"
                    end
                    local edge = {
                        kind = planned_kind,
                        from = from,
                        to = to,
                        x = x,
                        destination = destination,
                        rise = rise,
                        cost = cost,
                        provenance = provenance,
                        directional_launch = launch,
                    }
                    if planned_kind == "rope" then edge.rope_index = rope_index end
                    if options.allow_walkoff_drop and planned_kind == "drop" and rise > 0 then
                        -- 靠走落跨不过宽缺口时，优先选择可行的跳跃或绳路，不删除仅存的候选。
                        local gap = math.max(platforms[to].left - platforms[from].right, platforms[from].left - platforms[to].right)
                        if gap > effective_speed * math.sqrt(2 * rise / NORMAL_GRAVITY) + RUNUP_EDGE_INSET then
                            beyond_reference_edges[edge] = true
                        end
                    end
                    adjacency[from] = adjacency[from] or {}
                    adjacency[from][#adjacency[from] + 1] = edge
                    edges[#edges + 1] = edge
                end
            end
        end
    end

    for _, shortcut in ipairs(graph.shortcuts or {}) do
        local from, to = shortcut.from, shortcut.to
        if shortcut.kind == "portal" and valid_platform(from) and valid_platform(to)
            and (from ~= to or shortcut.source_index)
            and finite_number(shortcut.x) and finite_number(shortcut.destination)
            and finite_number(shortcut.y) and finite_number(shortcut.target_y)
            and finite_number(shortcut.trigger_cost) and shortcut.trigger_cost >= 0
            and type(shortcut.shortcut_id) == "string" and type(shortcut.name) == "string"
            and type(shortcut.target_name) == "string" and shortcut.activation == "up"
            and not (shortcut.source_index and blocked[shortcut.shortcut_id])
            and not edge_blocked(from, to) then
            local cost = shortcut.trigger_cost
                + (math.abs(shortcut.x - platform_x[from]) + math.abs(shortcut.destination - platform_x[to]))
                    / effective_speed
            local edge = {
                kind = "portal",
                shortcut_id = shortcut.shortcut_id,
                source_index = shortcut.source_index,
                catalog_version = shortcut.catalog_version,
                from = from,
                to = to,
                x = shortcut.x,
                y = shortcut.y,
                destination = shortcut.destination,
                target_x = shortcut.destination,
                target_y = shortcut.target_y,
                map_id = shortcut.map_id,
                name = shortcut.name,
                target_name = shortcut.target_name,
                activation = "up",
                reuse_delay = shortcut.reuse_delay,
                timeout = shortcut.timeout,
                landing_radius = shortcut.landing_radius,
                cost = cost,
                provenance = shortcut.source_index and "scene_portal" or "verified_shortcut",
            }
            shortcut_costs[edge] = shortcut.trigger_cost
            adjacency[from] = adjacency[from] or {}
            adjacency[from][#adjacency[from] + 1] = edge
            edges[#edges + 1] = edge
        end
    end

    -- Keep the ordinary-flight estimate separate from geometry and edge costs.
    local max_rise = math.min(model.jump_rise, max_jump_height)
    local round_trip = all_landings and options.round_trip
    local reach = max_rise + model.stand_height
    local apex_time = math.sqrt(2 * math.max(0, max_jump_height) / NORMAL_GRAVITY)
    for from, source in ipairs(platforms) do
        for to, target in ipairs(platforms) do
            if from ~= to and target.left - source.right <= reach and source.left - target.right <= reach
                and not edge_blocked(from, to) then
                local x, destination, rise, beyond_reference = horizontal_launch(source, target, from, to, platforms, walls,
                    model, max_rise, apex_time, speed, round_trip or graph.supported_edges ~= nil)
                if x then
                    local launch = directional_launch(source, target, from, to, x, destination, rise,
                        walls, speed, max_rise, "horizontal_jump")
                    if not launch.unavailable then
                        local edge = {kind="horizontal_jump", from=from, to=to, x=x, destination=destination,
                            rise=rise, cost=0.8 + math.abs(destination - x) / effective_speed,
                            provenance="derived_horizontal", directional_launch=launch}
                        if beyond_reference then beyond_reference_edges[edge] = true end
                        adjacency[from] = adjacency[from] or {}
                        adjacency[from][#adjacency[from] + 1] = edge
                        edges[#edges + 1] = edge
                    end
                end
            end
        end
    end

    -- Derive vertical platform-through relations without changing the native snapshot.
    for from, source in ipairs(platforms) do
        for to, target in ipairs(platforms) do
            if from ~= to and not edge_blocked(from, to) then
                local left = math.max(source.left, target.left) + 8
                local right = math.min(source.right, target.right) - 8
                if left <= right and target.right - target.left >= model.min_platform_width then
                    local x = (left + right) / 2
                    local lo, hi = x - 8, x + 8
                    local source_top, source_bottom = height_range(source, lo, hi, true)
                    local target_top, target_bottom = height_range(target, lo, hi, true)
                    -- The client caps downjump height. Require the existing x +/- 8
                    -- launch strip to prove a gap strictly below 600px.
                    local clear = source_top and target_top and target_top > source_bottom
                        and target_bottom - source_top < 600
                    if clear then
                        for i, platform in ipairs(platforms) do
                            if i ~= from and i ~= to then
                                local top, bottom = height_range(platform, lo, hi)
                                if allow_overhead_drop then
                                    -- 只拒绝真正夹在起跳面与落地面之间的平台；头顶上方的
                                    -- 平台不在下落走廊里。
                                    if top and bottom and top > source_bottom and top < target_bottom then
                                        clear = false
                                        break
                                    end
                                elseif top and top <= target_bottom and bottom >= source_top - model.stand_height then
                                    clear = false
                                    break
                                end
                            end
                        end
                    end
                    if clear then
                        for i = 1, #graph.walls, 3 do
                            local wx, top, bottom = graph.walls[i], graph.walls[i+1], graph.walls[i+2]
                            if wx >= lo - model.wall_margin and wx <= hi + model.wall_margin
                                and top <= target_bottom and bottom >= source_top - model.stand_height then
                                clear = false
                                break
                            end
                        end
                    end
                    if clear then
                        local edge = {kind="downjump", from=from, to=to, x=x, destination=x,
                            rise=height_range(target, x, x) - height_range(source, x, x),
                            cost=0.6 + math.abs(platform_x[to] - platform_x[from]) / effective_speed,
                            provenance="derived_downjump"}
                        adjacency[from] = adjacency[from] or {}
                        adjacency[from][#adjacency[from] + 1] = edge
                        edges[#edges + 1] = edge
                    end
                end
            end
        end
    end

    -- Rope nodes are appended after the platform nodes. Each rope is a vertical
    -- channel that can be entered from a platform, climbed, jumped across to
    -- another rope, and left onto a platform.
    local rope_nodes = {}
    for _, entry in ipairs(graph.rope_nodes or {}) do
        local replaced = false
        for _, target in ipairs(rope_targets or {}) do
            if entry.rope == target.index and math.abs(entry.y - target.y) < 0.001 then replaced = true; break end
        end
        if not replaced then rope_nodes[#rope_nodes + 1] = entry end
    end
    for _, target in ipairs(rope_targets or {}) do
        rope_nodes[#rope_nodes + 1] = {node = target.node, rope = target.index, y = target.y}
        platform_x[target.node] = target.rope.x
    end
    local ropes = type(graph.ropes) == "table" and graph.ropes or {}
    local rope_by_index, rope_entries = {}, {}
    local node_x = {}
    for index = 1, platform_count do node_x[index] = platform_x[index] end
    for _, rope in ipairs(ropes) do rope_by_index[rope.index] = rope end
    for _, entry in ipairs(rope_nodes) do
        local rope = rope_by_index[entry.rope]
        if rope then
            node_x[entry.node] = rope.x
            local entries = rope_entries[entry.rope]
            if entries then
                entries[#entries + 1] = entry
            else
                rope_entries[entry.rope] = {entry}
            end
        end
    end
    local function add_edge(edge)
        edge.provenance = edge.provenance or "derived_" .. edge.kind
        -- A portal node must be reached by a confirmed rope climb, not a grab
        -- that can attach at an arbitrary height along the rope.
        local target = rope_target_by_node and rope_target_by_node[edge.to]
        if target and edge.kind ~= "rope_climb" then return end
        if target then edge.rope_portal = true end
        if edge_blocked(edge.from, edge.to) then return end
        adjacency[edge.from] = adjacency[edge.from] or {}
        adjacency[edge.from][#adjacency[edge.from] + 1] = edge
        edges[#edges + 1] = edge
    end

    for _, rope in ipairs(ropes) do
        local entries = rope_entries[rope.index]
        if entries then
            table.sort(entries, function(left, right) return left.y < right.y end)
            for index = 1, #entries - 1 do
                local lower, upper = entries[index], entries[index + 1]
                local rise = upper.y - lower.y
                add_edge({kind="rope_climb", from=lower.node, to=upper.node, x=rope.x,
                    destination=rope.x, rise=rise, rope_index=rope.index, target_y=upper.y,
                    cost=math.abs(rise) / 100 + 0.02})
                add_edge({kind="rope_climb", from=upper.node, to=lower.node, x=rope.x,
                    destination=rope.x, rise=-rise, rope_index=rope.index, target_y=lower.y,
                    cost=math.abs(rise) / 100 + 0.02})
            end
        end
    end

    for from, source in ipairs(platforms) do
        for _, rope in ipairs(ropes) do
            local launch_x = math.max(source.left, math.min(source.right, rope.x))
            local gap = math.abs(rope.x-launch_x)
            local direct = graph.supported_edges and 10 or 6
            local directional = gap > direct and gap <= 70 and directional_launch(source, nil, from, nil,
                launch_x, rope.x, 0, walls, speed, math.min(model.jump_rise,max_jump_height), "rope_grab") or nil
            if graph.supported_edges and directional and not directional.unavailable then
                -- 侧抓只在下降段生效。高速靠近时让绳轴落在顶点之后，保留原助跑走廊。
                local early = math.min(speed * apex_time, math.abs(rope.x - directional.start_x) - 12)
                if early > math.abs(rope.x - directional.launch_x) then
                    directional.launch_x = rope.x - directional.sign * early
                    directional.runup_distance = math.abs(directional.start_x - directional.launch_x)
                end
            end
            local corridor_launch_x = directional and directional.launch_x or launch_x
            local launch_y = height_range(source, corridor_launch_x, corridor_launch_x, true)
            local horizontal = math.abs(rope.x - corridor_launch_x)
            local horizontal_limit = 70 + math.abs(corridor_launch_x-launch_x)
            if launch_y and horizontal <= horizontal_limit and not (graph.supported_edges and directional and directional.unavailable) then
                local span_left, span_right = math.min(corridor_launch_x, rope.x), math.max(corridor_launch_x, rope.x)
                local grab_rise = round_trip and max_rise or model.jump_rise
                local apex_y = launch_y - grab_rise
                local overhangs = {}
                for index, platform in ipairs(platforms) do
                    if index ~= from then
                        local near, far = height_range(platform, span_left, span_right)
                        if near then overhangs[#overhangs + 1] = {near, far} end
                    end
                end
                -- The window covers both a jump-grab above the platform and a
                -- falling grab below its edge.
                for _, entry in ipairs(rope_entries[rope.index] or {}) do
                    local grab_y = entry.y
                    if grab_y >= apex_y and grab_y <= launch_y + 220 then
                        local clear = true
                        for _, overhang in ipairs(overhangs) do
                            if overhang[1] <= grab_y and overhang[2] >= apex_y then
                                clear = false
                                break
                            end
                        end
                        if clear then
                            for index = 1, #walls, 3 do
                                local wall_x, top, bottom = walls[index], walls[index + 1], walls[index + 2]
                                if wall_x > span_left and wall_x < span_right then
                                    local clear_above = math.max(0, launch_y - top) <= grab_rise
                                    local pass_below = math.min(launch_y, grab_y) - model.stand_height >= bottom
                                    if not clear_above and not pass_below then
                                        clear = false
                                        break
                                    end
                                end
                            end
                        end
                        if clear then
                            local rise = grab_y - launch_y
                            local edge_launch
                            if directional then
                                edge_launch = {}
                                for key,value in pairs(directional) do edge_launch[key]=value end
                                edge_launch.source={}
                                for key,value in pairs(directional.source) do edge_launch.source[key]=value end
                                edge_launch.target={platform=nil,node=entry.node,x=rope.x,y=grab_y}
                            end
                            local cost = 0.3 + horizontal / effective_speed + math.abs(rise) / 200
                            if not scene_endpoints and from == from_index and finite_number(options.start_x) then
                                cost = cost + math.abs(corridor_launch_x - options.start_x) / effective_speed
                            end
                            add_edge({kind="rope_grab", from=from, to=entry.node, x=launch_x,
                                destination=rope.x, rise=rise, rope_index=rope.index, grab_y=grab_y,
                                directional_launch=edge_launch, cost=cost})
                        end
                    end
                end
            end
        end
    end

    -- Jumping off a rope: the actor moves at 162.5px/s while rising 19px at most.
    local hop_speed, hop_gravity, hop_up = 162.5, NORMAL_GRAVITY, 277.5
    for _, from_rope in ipairs(ropes) do
        for _, to_rope in ipairs(ropes) do
            local entries = rope_entries[from_rope.index]
            if from_rope.index ~= to_rope.index and entries then
                local distance = math.abs(to_rope.x - from_rope.x)
                local airtime = distance / hop_speed
                if airtime > 2 * hop_up / hop_gravity then
                    local drop = -hop_up * airtime + hop_gravity / 2 * airtime * airtime
                    local rope_low, rope_high = math.min(to_rope.y1, to_rope.y2),
                        math.max(to_rope.y1, to_rope.y2)
                    local targets = rope_entries[to_rope.index]
                    for _, entry in ipairs(entries) do
                        local arrival_y = entry.y + drop
                        if arrival_y >= rope_low - 20 and arrival_y <= rope_high + 20 then
                            local grab_y = arrival_y
                            local target = nil
                            for _, candidate in ipairs(targets) do
                                if target == nil or math.abs(candidate.y - grab_y) < math.abs(target.y - grab_y) then
                                    target = candidate
                                end
                            end
                            add_edge({kind="rope_hop", from=entry.node, to=target.node, x=from_rope.x,
                                destination=to_rope.x, rise=grab_y - entry.y, from_rope_index=from_rope.index,
                                rope_index=to_rope.index, leave_y=entry.y, grab_y=grab_y,
                                cost=0.6 + distance / hop_speed + math.abs(grab_y - entry.y) / 200})
                        end
                    end
                end
            end
        end
    end

    for _, rope in ipairs(ropes) do
        -- 同一根绳各高度对应的平台落脚点完全相同，只需逐高度复核能否落到那里。
        local exits = {}
        for to, target in ipairs(platforms) do
            local margin = math.min(8, (target.right - target.left) / 4)
            local x = math.max(target.left + margin, math.min(target.right - margin, rope.x))
            local y = height_range(target, x, x, true)
            if y then exits[#exits + 1] = {to = to, x = x, y = y} end
        end
        for _, entry in ipairs(rope_entries[rope.index] or {}) do
            local rope_y = entry.y
            for _, exit in ipairs(exits) do
                local to, destination, target_y = exit.to, exit.x, exit.y
                local rise = target_y - rope_y
                if rise >= -19 then
                    local discriminant = hop_up * hop_up + 2 * hop_gravity * rise
                    local airtime = (hop_up + math.sqrt(discriminant)) / hop_gravity
                    local horizontal = math.abs(destination - rope.x)
                    local required = horizontal + 10
                    -- V17 普通场地下落达到终速后匀速，不再按无限加速缩短滞空时间。
                    -- 新执行体按实际落台判定，目的点已经内缩；10px 余量从近唇算，不能再扣一次。
                    local terminal = 670
                    local to_limit = (terminal + hop_up) / hop_gravity
                    if graph.supported_edges and airtime > to_limit then
                        local fall = (terminal * terminal - hop_up * hop_up) / (2 * hop_gravity)
                        airtime = to_limit + (rise - fall) / terminal
                        local target = platforms[to]
                        local gap = math.max(0, target.left - rope.x, rope.x - target.right)
                        required = math.max(horizontal, gap + 10)
                    end
                    if required <= hop_speed * airtime then
                        local span_left = math.min(rope.x, destination)
                        local span_right = math.max(rope.x, destination)
                        local apex_y = rope_y - 19
                        local clear = true
                        for index, platform in ipairs(platforms) do
                            if index ~= to then
                                local near, far = height_range(platform, span_left, span_right)
                                if near and near <= target_y and far >= apex_y then
                                    clear = false
                                    break
                                end
                            end
                        end
                        if clear then
                            for index = 1, #walls, 3 do
                                local wall_x, top, bottom = walls[index], walls[index + 1], walls[index + 2]
                                if wall_x > span_left and wall_x < span_right then
                                    local clear_above = math.max(0, rope_y - top) <= 19
                                    local pass_below = math.min(rope_y, target_y) - model.stand_height >= bottom
                                    if not pass_below and graph.supported_edges and bottom < apex_y and rise > 0 then
                                        -- 悬墙靠近落台时角色已下落。按最早进入墙边余量区的时刻核对头顶净空。
                                        local t = (math.abs(wall_x - rope.x) - model.wall_margin) / math.max(hop_speed, speed * 1.3)
                                            - NORMAL_STEP_SECONDS
                                        if t > hop_up / hop_gravity then
                                            local u = math.min(to_limit, t)
                                            local y = rope_y - hop_up * u + hop_gravity / 2 * u * u + terminal * (t-u)
                                            pass_below = y - model.stand_height >= bottom
                                        end
                                    end
                                    if not clear_above and not pass_below then
                                        clear = false
                                        break
                                    end
                                end
                            end
                        end
                        if clear then
                            local arrival_cost = 0
                            if to == to_index and finite_number(options.goal_x) then
                                arrival_cost = math.abs(destination - options.goal_x) / effective_speed
                            end
                            add_edge({kind="rope_leave", from=entry.node, to=to, x=rope.x,
                                destination=destination, rise=rise, rope_index=rope.index,
                                cost=0.3 + horizontal / hop_speed + math.abs(rise) / 200 + arrival_cost})
                        end
                    end
                end
            end
        end
    end

    -- 走到平台边缘后走出去的通用下落边。原版候选只包含少量 drop 连接；
    -- 当下层平台与当前平台没有竖直重叠时，没有这条边就只能绕绳。
    if options.allow_walkoff_drop == true then
        local platform_span = {}
        for index, platform in ipairs(platforms) do
            local top, bottom = height_range(platform, platform.left, platform.right, true)
            platform_span[index] = top and {top = top, bottom = bottom} or nil
        end
        local max_walkoff_reach = speed * math.sqrt(2 * model.drop_max / NORMAL_GRAVITY) + 8
        for from, source in ipairs(platforms) do
            local source_span = platform_span[from]
            if source_span and (source.open_left or source.open_right) then
                for to, target in ipairs(platforms) do
                    local target_span = platform_span[to]
                    local reachable = target_span and target_span.top > source_span.bottom + model.drop_min
                        and target_span.top <= source_span.bottom + model.drop_max
                        and target.right >= source.left - max_walkoff_reach
                        and target.left <= source.right + max_walkoff_reach
                    if from ~= to and reachable and not edge_blocked(from, to) then
                        for _, side in ipairs({-1, 1}) do
                        local open = side < 0 and source.open_left or source.open_right
                        if open then
                            local launch_x = side < 0 and source.left or source.right
                            local source_y = height_range(source, launch_x, launch_x)
                            if finite_number(source_y) then
                                local landing = side < 0 and target.right or target.left
                                local target_y, drop
                                for _ = 1, 4 do
                                    target_y = height_range(target, landing or launch_x, landing or launch_x)
                                    if not finite_number(target_y) then break end
                                    drop = target_y - source_y
                                    if drop < model.drop_min or drop > model.drop_max then break end
                                    local reach = speed * math.sqrt(2 * drop / NORMAL_GRAVITY)
                                    landing = launch_x + side * reach
                                    if landing < target.left or landing > target.right then break end
                                end
                                if finite_number(landing) and finite_number(target_y) and finite_number(drop)
                                    and drop >= model.drop_min and drop <= model.drop_max
                                    and landing >= target.left and landing <= target.right then
                                    local blocked = false
                                    local left, right = math.min(launch_x, landing), math.max(launch_x, landing)
                                    for index, platform in ipairs(platforms) do
                                        if index ~= from and index ~= to then
                                            local top, bottom = height_range(platform, left - 4, right + 4)
                                            if top and bottom and top > source_y and top < target_y then
                                                blocked = true
                                                break
                                            end
                                        end
                                    end
                                    if not blocked then
                                        for index = 1, #walls, 3 do
                                            local wall_x, top, bottom = walls[index], walls[index + 1], walls[index + 2]
                                            if wall_x > launch_x and wall_x < landing
                                                and top <= target_y and bottom >= source_y then
                                                blocked = true
                                                break
                                            end
                                        end
                                    end
                                    if not blocked then
                                        add_edge({kind = "drop", from = from, to = to, x = launch_x,
                                            destination = landing, rise = drop,
                                            cost = 0.4 + math.abs(landing - launch_x) / effective_speed,
                                            provenance = "derived_walkoff_drop"})
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
            end
        end

    for _, outgoing in pairs(adjacency) do
        table.sort(outgoing, function(left, right)
            if left.to ~= right.to then return left.to < right.to end
            return left.kind < right.kind
        end)
    end

    -- Compare shortcuts with walking using the same endpoint-aware cost.
    -- Only expand arrival positions when both ends are known and a
    -- shortcut is in the graph; other callers/maps keep the platform search.
    local start_x, goal_x = options.start_x, options.goal_x
    local positioned = all_landings or (scene_endpoints or next(shortcut_costs) ~= nil) and not rope_targets
        and finite_number(start_x) and height_range(platforms[from_index], start_x, start_x) ~= nil
        and type(goal_x) == "table"
    if positioned and not all_landings then
        for index in pairs(target_platforms or {[to_index] = true}) do
            local x = goal_x[index]
            if not finite_number(x) or not height_range(platforms[index], x, x) then
                positioned = false
                break
            end
        end
    end
    local motion, minimum_cost_per_x = {}, positioned and 1 / effective_speed or math.huge
    local fixed_motion = {walk=0, step=0.05, jumpup=0.6, drop=0.4, downjump=0.6}
    for _, edge in ipairs(edges) do
        local dx, cost
        if positioned then
            local launch = edge.directional_launch
            local align_x = launch and not launch.unavailable and launch.start_x or edge.x
            local fixed = fixed_motion[edge.kind]
            cost = shortcut_costs[edge] or (fixed and fixed + math.abs(edge.destination - edge.x) / effective_speed)
                or edge.cost
            -- 规划时的末选惩罚不是实际耗时。
            if all_landings and edge.provenance == "native_drop_promoted" then cost = cost - 1000 end
            cost = cost + math.abs(edge.x - align_x) / effective_speed
            motion[edge] = {align_x=align_x, cost=cost}
            dx = math.abs(edge.destination - align_x)
        else
            dx, cost = math.abs(node_x[edge.to] - node_x[edge.from]), edge.cost
        end
        if dx > 0 then minimum_cost_per_x = math.min(minimum_cost_per_x, cost / dx) end
    end
    if minimum_cost_per_x == math.huge then minimum_cost_per_x = 0 end
    local function heuristic(index, x)
        if all_landings or target_platforms or (rope_targets and #rope_targets > 1) then return 0 end
        if positioned then return minimum_cost_per_x * math.abs(goal_x[to_index] - x) end
        return minimum_cost_per_x * math.abs(platform_x[to_index] - node_x[index])
    end
    local function entry_before(left, right)
        if left.estimate ~= right.estimate then return left.estimate < right.estimate end
        if left.from ~= right.from then return left.from < right.from end
        if left.to ~= right.to then return left.to < right.to end
        if left.kind ~= right.kind then return left.kind < right.kind end
        if left.index ~= right.index then return left.index < right.index end
        return (left.x or 0) < (right.x or 0)
    end

    -- For a lower destination, first search without descending rope transitions.
    -- Fall back to the full graph only if no such path exists; this avoids a
    -- magic penalty that can be outweighed by map size or walking speed.
    local source_y = not all_landings and height_range(platforms[from_index], platform_x[from_index], platform_x[from_index])
    local target_y
    if not all_landings and not target_platforms and not (rope_targets and #rope_targets > 1) then
        target_y = rope_targets and rope_targets[1].y
            or height_range(platforms[to_index], platform_x[to_index], platform_x[to_index])
    end
    local prefer_fall = not target_platforms and source_y and target_y and target_y > source_y
    local supported = graph.supported_edges
    local function search(avoid_descending_rope, avoid_beyond_reference, origin, x0, portal_ready)
        local landings = all_landings and {} or nil
        origin, x0 = origin or from_index, x0 or start_x
        local position_keys = {}
        local function node_key(index, x)
            if not positioned then return index end
            local keys = position_keys[index]
            if not keys then keys = {}; position_keys[index] = keys end
            if not keys[x] then keys[x] = {} end
            return keys[x]
        end
        local first = node_key(origin, x0)
        local distances = {[first] = 0}
        local open = {{index=origin, key=first, x=positioned and x0 or nil, portal_ready=portal_ready,
            from=origin, to=origin, kind="", cost=0, estimate=heuristic(origin, x0)}}
        -- 逆序维护候选表，每次只插入新候选，取最低代价时不再整表排序、搬移。
        local function enqueue(candidate)
            local lo, hi = 1, #open + 1
            while lo < hi do
                local mid = (lo + hi) // 2
                if entry_before(open[mid], candidate) then hi = mid else lo = mid + 1 end
            end
            table.insert(open, lo, candidate)
        end
        local closed, selected, selected_rank, selected_cost, selected_rope = {}
        while #open > 0 do
            local current = table.remove(open)
            if positioned and selected_rank == (best_rank or 1) and current.estimate >= selected_cost then break end
            if not closed[current.key] and current.cost == distances[current.key] then
                local rope = rope_target_by_node and rope_target_by_node[current.index]
                local rank = target_platforms and target_platforms[current.index]
                local preferred = current.index == to_index and (not positioned or not target_platforms)
                    or rope or (rank and rank == best_rank)
                if landings and current.index <= platform_count then
                    local points = landings[current.index] or {}
                    points[#points + 1] = {x = current.x, eta = current.cost, portal_ready = current.portal_ready}
                    landings[current.index] = points
                elseif preferred and not positioned then
                    selected, selected_rope = current, rope
                    break
                elseif preferred or rank then
                    local cost = current.cost
                    if positioned then cost = cost + math.abs(current.x - goal_x[current.index]) / effective_speed end
                    rank = rank or 1
                    if not selected_rank or rank < selected_rank or rank == selected_rank and cost < selected_cost then
                        selected, selected_rank, selected_cost = current, rank, cost
                    end
                end
                closed[current.key] = true
                for _, edge in ipairs(adjacency[current.index] or {}) do
                    local descending_rope = (edge.kind == "rope" or edge.kind == "rope_climb"
                        or edge.kind == "rope_grab" or edge.kind == "rope_leave" or edge.kind == "rope_hop")
                        and edge.rise and edge.rise > 0
                    local forbidden = has_kind_blocks and (blocked[string.format("%d:%d:%s", edge.from, edge.to, edge.kind)]
                        or blocked[tostring(edge.from) .. ":" .. tostring(edge.to) .. ":" .. edge.kind])
                    local key = node_key(edge.to, edge.destination)
                    if not closed[key] and not forbidden and (not supported or supported[edge.kind])
                        and not (graph.blocked_ropes and graph.blocked_ropes[edge.rope_index])
                        and not (avoid_descending_rope and descending_rope)
                        and not (avoid_beyond_reference and beyond_reference_edges[edge]) then
                        local action = motion[edge]
                        local cost = action and action.cost + math.abs(current.x - action.align_x) / effective_speed
                            or edge.cost
                        -- 连续按门的间隔扣除上一段已计入的传送时间，走到入口的时间可抵等待。
                        local ready = current.portal_ready
                        if round_trip and edge.kind == "portal" then
                            -- 折返点不是一次新的进图。上次按门后的等待可由中途步行、跳跃等抵扣。
                            local trigger = shortcut_costs[edge]
                            if ready then cost = math.max(cost, ready - current.cost + trigger) end
                            ready = edge.reuse_delay and current.cost + cost - trigger + edge.reuse_delay
                        elseif action and edge.kind == "portal" and current.edge and current.edge.reuse_delay then
                            cost = math.max(cost, current.edge.reuse_delay - shortcut_costs[current.edge] + action.cost)
                        end
                        local distance = current.cost + cost
                        if distances[key] == nil or distance < distances[key] then
                            distances[key] = distance
                            enqueue({
                                index=edge.to, key=key, x=positioned and edge.destination or nil,
                                from=edge.from, to=edge.to, kind=edge.kind, cost=distance,
                                estimate=distance + heuristic(edge.to, edge.destination),
                                parent=current, edge=edge, portal_ready=ready,
                            })
                        end
                    end
                end
            end
        end
        if landings then return landings end
        if not selected then return nil end
        local path, current = {}, selected
        while current.edge do
            table.insert(path, 1, current.edge)
            current = current.parent
        end
        return path, selected.index, selected_rope
    end
    if all_landings then
        return function(origin, x, portal_ready)
            -- 超出运动参考的末选尝试可以留给执行器，不能据此声称存在返程。
            return search(false, round_trip, origin, x, portal_ready)
        end
    end
    local has_reference_edges = next(beyond_reference_edges) ~= nil
    local function search_route(avoid_descending_rope)
        if not has_reference_edges then return search(avoid_descending_rope, false) end
        local path, selected, rope = search(avoid_descending_rope, true)
        if not path then return search(avoid_descending_rope, false) end
        if target_platforms and target_platforms[selected] ~= best_rank then
            -- The reference must not displace a better-ranked target.
            local full_path, full_target, full_rope = search(avoid_descending_rope, false)
            if full_path and target_platforms[full_target] < target_platforms[selected] then
                return full_path, full_target, full_rope
            end
        end
        return path, selected, rope
    end
    -- Apply the reference preference within each existing rope phase.
    local path, selected, selected_rope
    if prefer_fall and supported and has_reference_edges then
        -- 新执行体先找参考范围内的路径，即使需要向下离绳，也优于明知超程的直接横跳。
        path, selected, selected_rope = search(true, true)
        if not path then path, selected, selected_rope = search(false, true) end
        if not path then path, selected, selected_rope = search(true, false) end
        if not path then path, selected, selected_rope = search(false, false) end
        if not path then return nil, "no_path" end
    elseif prefer_fall then path, selected, selected_rope = search_route(true) end
    if not path then path, selected, selected_rope = search_route(false) end
    if path then
        for _, edge in ipairs(path) do edge.cost = nil end
        if target_platforms then return path, nil, selected end
        if options.rope_targets ~= nil then return path, nil, selected_rope and selected_rope.index end
        return path
    end
    return nil, "no_path"
end

function M.plan(graph, from_index, to_index, options)
    return plan(graph, from_index, to_index, options, false)
end

-- 同一地形和移动属性只生成一次边。每个起点一次搜索，保留各平台的不同落脚横坐标，
-- 调用方再加落地到各目标的步行时间。仅供比较耗时，具体执行仍由 plan 选择路线。
-- round_trip 模式中搜索函数第三参和落点 portal_ready 都以本段起步为零点，单位为秒。
function M.arrivals(graph, options)
    return plan(graph, nil, nil, {
        speed = options.speed, max_jump_height = options.max_jump_height, blocked = options.blocked,
        round_trip = options.round_trip == true,
        allow_overhead_drop = true, allow_walkoff_drop = true,
    }, true)
end

return M
