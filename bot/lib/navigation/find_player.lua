-- 复用原生找人邮箱；只返回本图的普通门户，过门后由跟随主控重新确认目标。
local M = {}

local function read(path)
    local file = io.open(path, "rb")
    if not file then return end
    local data = file:read("a")
    file:close()
    return data and data:gsub("\r\n", "\n")
end

local function publish(path, data)
    local temporary = path .. ".tmp"
    local file = io.open(temporary, "wb")
    if not file then return false end
    local written = file:write(data)
    if file:close() and written then
        -- Wine 的 rename 不覆盖旧文件。只有主控发布这两个固定槽。
        if os.rename(temporary, path) then return true end
        if read(path) and os.remove(path) and os.rename(temporary, path) then return true end
    end
    os.remove(temporary)
    return false
end

function M.cancel(query)
    for _, suffix in ipairs({".active", ".request"}) do
        local path = query.path .. suffix
        if read(path) == query.identity then os.remove(path) end
    end
    query.closed = true
end

function M.new(context, target)
    local world, actor, tick, memory = context.game.world, context.game.character, context.tick, context.state
    local map = world and math.tointeger(world.map_id)
    local generation = world and math.tointeger(world.scene_generation)
    local character = actor and math.tointeger(actor.id)
    if not map or map <= 0 or map >= 999999999 or world.ready == false or not generation or generation <= 0
        or not character or character <= 0 or not tick.script_id or not tick.script_id:match("^[%w_-]+$") then
        return nil, "find_identity_unavailable"
    end
    memory.find_player_seq = (memory.find_player_seq or 0) + 1
    local id = tick.script_id .. "_" .. memory.find_player_seq
    if #id > 128 then return nil, "find_identity_unavailable" end
    local query = {
        root = memory.bot_root, path = memory.bot_root .. "/follow-find", id = id,
        identity = "id=" .. id .. "\ntarget=" .. target .. "\n",
        session = tick.script_id, character = character, instance = world.instance_id,
        generation = generation, map_id = map,
        -- 原生每 500 ms 领取，发起后最多等待 8 秒；另留一轮收件时间。
        deadline = tick.time + 10,
    }
    if not publish(query.path .. ".active", query.identity) or not publish(query.path .. ".request", query.identity) then
        M.cancel(query)
        return nil, "find_request_failed"
    end
    return query
end

-- WriteSummonRoute 的紧凑格式只写每段的出发图。第二段出发图就是第一段的落点；
-- 只有一段时落点才是最终地图。先核对完整序列，不能把截断的路线当成直达。
local function first_leg(query, goal)
    local data = read(query.root .. "/route.follow.json")
    local header = ('{"request_id":"%s","from":%d,"goal":%d,"legs":['):format(query.id, query.map_id, goal)
    if not data or data:sub(1, #header) ~= header then return end
    local first, seen, offset = nil, {}, #header + 1
    while true do
        local map, portal, x, y, after = data:match(
            '^{"map":(%d+),"portal":"([^"\\%c]+)","x":(%-?%d+),"y":(%-?%d+)}()', offset)
        if not map then return end
        map, x, y = tonumber(map), tonumber(x), tonumber(y)
        if map <= 0 or map >= 999999999 or map == goal or seen[map] or not utf8.len(portal)
            or x < -2147483648 or x > 2147483647 or y < -2147483648 or y > 2147483647 then return end
        seen[map] = true
        if not first then
            if map ~= query.map_id then return end
            first = {map_id = map, portal = portal, x = x, y = y, goal = goal}
        elseif not first.target_map_id then
            first.target_map_id = map
        end
        if data:sub(after, after) ~= "," then
            if not data:match("^%]}\n?$", after) then return end
            first.target_map_id = first.target_map_id or goal
            return first
        end
        offset = after + 1
    end
end

local terminal = {
    same_map = true, different_channel = true, cash_shop = true, itc = true, no_route = true,
    invalid = true, busy = true, uncertain = true, send_failed = true, timeout_or_offline = true,
}

function M.poll(context, query)
    if query.closed then return nil, query.reason or "find_cancelled" end
    local world, actor = context.game.world, context.game.character
    local leg, reason
    if not world or world.ready == false or world.map_id ~= query.map_id or world.scene_generation ~= query.generation
        or world.instance_id ~= query.instance or not actor or actor.id ~= query.character
        or context.tick.script_id ~= query.session or context.state.bot_root ~= query.root then
        reason = "find_owner_changed"
    elseif context.tick.time >= query.deadline then
        reason = "find_timeout"
    elseif read(query.path .. ".active") ~= query.identity then
        reason = "find_cancelled"
    else
        local data = read(query.path .. ".result")
        if not data or data:sub(1, #query.identity) ~= query.identity then return nil, "pending" end
        local body = data:sub(#query.identity + 1)
        local status = body:match("^status=([a-z_]+)\n$")
        local from, goal = body:match("^status=route_ready\nfrom=(%d+)\ngoal=(%d+)\n$")
        goal = tonumber(goal)
        if terminal[status] then
            reason = status
        elseif tonumber(from) == query.map_id and goal > 0 and goal < 999999999 and goal ~= query.map_id then
            leg = first_leg(query, goal)
            if not leg then reason = "invalid_find_route" end
        else
            reason = "invalid_find_response"
        end
    end
    M.cancel(query)
    query.reason = reason
    return leg, reason
end

return M
