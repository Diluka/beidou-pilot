-- 普通移动的只读估算。折返从指定站位重新搜索，不倒放来路，也不缓存角色快照。
local terrain = require("lib.terrain")
local M = {}

local function leg(landings, speed, to, goal)
    local best, ready
    for _, point in ipairs(landings[to] or {}) do
        local eta = point.eta + math.abs(point.x - goal) / speed
        if not best or eta < best then
            best = eta
            ready = point.portal_ready and math.max(0, point.portal_ready - eta)
        end
    end
    return best, ready
end

function M.estimate(graph, character, goal_platform, goal_x, blocked, max_expansions)
    if not character or character.on_ground ~= true or character.on_rope ~= false then
        return nil, "not_standing"
    end
    local motion = character.movement
    local speed, jump = motion and motion.max_speed, motion and motion.max_jump_height
    if type(speed) ~= "number" or not (speed > 0 and speed < math.huge)
        or type(jump) ~= "number" or not (jump > 0 and jump < math.huge) then
        return nil, "movement_unknown"
    end
    local target = graph and graph.platforms[goal_platform]
    if not target or type(goal_x) ~= "number" then return nil, "invalid_goal" end
    local segments, goal_y = target.segments
    for i = 1, #segments, 4 do
        local left, right, y1, y2 = segments[i], segments[i + 1], segments[i + 2], segments[i + 3]
        if left <= goal_x and goal_x <= right then
            goal_y = left == right and y1 or y1 + (goal_x - left) / (right - left) * (y2 - y1)
            break
        end
    end
    local to, landing = terrain.platform_at(graph, goal_x, goal_y, 20, true)
    if to ~= goal_platform or landing.ambiguous then return nil, "invalid_goal" end
    local from, match = terrain.platform_at(graph, character.x, character.y, 20, true)
    if not from or match.ambiguous then return nil, "platform_unknown" end

    local out, back, ready
    if from == to and (not graph.shortcuts or #graph.shortcuts == 0) then
        -- 与执行器的同台直走一致，不为一次平移构造全图边。
        out = math.abs(goal_x - character.x) / speed
        back = out
    else
        local search, reason = terrain.arrivals(graph, {
            speed = speed, max_jump_height = jump, blocked = blocked, round_trip = true,
            max_expansions = max_expansions,
        })
        if not search then return nil, reason end
        local landings = search(from, character.x)
        if not landings then return nil, "estimate_limit" end
        out, ready = leg(landings, speed, to, goal_x)
        if not out then return nil, "no_path" end
        landings = search(to, goal_x, ready)
        if not landings then return nil, "estimate_limit" end
        back = leg(landings, speed, from, character.x)
    end
    local result = {from_platform = from, out_ms = math.floor(out * 1000 + 0.5)}
    -- 运动模型已经包含当前增益；这里只核对有效期，不再叠加属性或猜测失效后的值。
    if not back then
        result.reason = "no_return_path"
    elseif character.buffs_status ~= "ok" or not character.buffs then
        result.reason = "buff_duration_unknown"
    else
        for _, buff in ipairs(character.buffs) do
            if buff.stat == "SPEED" or buff.stat == "JUMP" then
                if not buff.remaining_ms or buff.duration_ms == 0 then
                    result.reason = "buff_duration_unknown"
                    break
                elseif buff.remaining_ms <= (out + back) * 1000 then
                    result.reason = "buff_expiring"
                    result.valid_ms = math.min(result.valid_ms or math.huge, buff.remaining_ms)
                end
            end
        end
    end
    if result.reason then return result, result.reason end
    result.back_ms = math.floor(back * 1000 + 0.5)
    result.total_ms = result.out_ms + result.back_ms
    return result
end

return M
