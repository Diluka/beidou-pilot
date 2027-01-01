-- 找人只确认同频道目标地图，由跟随主控决定如何前往。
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

local terminal = {
    same_map = true, different_channel = true, cash_shop = true, itc = true, no_route = true,
    invalid = true, busy = true, uncertain = true, send_failed = true, timeout_or_offline = true,
}

function M.poll(context, query)
    if query.closed then return nil, query.reason or "find_cancelled" end
    local world, actor = context.game.world, context.game.character
    local goal, reason
    if not world or world.ready == false or world.map_id ~= query.map_id or world.scene_generation ~= query.generation
        or world.instance_id ~= query.instance or not actor or actor.id ~= query.character
        or context.tick.script_id ~= query.session or context.state.bot_root ~= query.root then
        reason = "find_owner_changed"
    elseif read(query.path .. ".active") ~= query.identity then
        reason = "find_cancelled"
    else
        local data = read(query.path .. ".result")
        local body = data and data:sub(1, #query.identity) == query.identity and data:sub(#query.identity + 1)
        local status = body and body:match("^status=([a-z_]+)\n$")
        -- 晚读的同图回信只让主控等待现场；异图定位过期后绝不据此选路或确认消费。
        if context.tick.time >= query.deadline and status ~= "same_map" then
            reason = "find_timeout"
        elseif not body then
            return nil, "pending"
        elseif terminal[status] then
            reason = status
        else
            local from, destination = body:match("^status=located\nfrom=(%d+)\ngoal=(%d+)\n$")
            destination = tonumber(destination)
            if tonumber(from) == query.map_id and destination > 0 and destination < 999999999
                and destination ~= query.map_id then
                goal = destination
            else
                reason = "invalid_find_response"
            end
        end
    end
    M.cancel(query)
    query.reason = reason
    return goal, reason
end

return M
