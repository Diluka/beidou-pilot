-- 单个主控使用的路线邮箱。只解析数据，不把响应作为 Lua 代码加载，也不在这里决定走法。
local M = {}

local function positive(value)
    return type(value) == "number" and math.tointeger(value) and value > 0
end

local function owns(context, state)
    local world, character = context.game.world, context.game.character
    return world and world.ready and character and character.id == state.character
        and world.instance_id == state.instance and world.scene_generation == state.generation
        and world.map_id == state.map_id and context.tick.script_id == state.session
end

local function current(state)
    local file = io.open(state.path .. ".request", "rb")
    if not file then return false end
    local header = file:read("*l")
    file:close()
    return header == state.header
end

-- 多个目标只查各自普通路线与目录直达价。指定一个目标时再查所有中转点到它的原生余程。
function M.new(context, map_id, goals, options)
    local world, actor = context.game.world, context.game.character
    if not world or not world.ready or not actor or not positive(actor.id) or not positive(world.scene_generation)
        or not positive(map_id) or map_id >= 999999999 or world.map_id ~= map_id
        or type(world.instance_id) ~= "string" or not world.instance_id:match("^[%w_-]+$")
        or type(context.tick.script_id) ~= "string" or #context.tick.script_id ~= 32
        or not context.tick.script_id:match("^[0-9a-f]+$") then
        return nil, "route_identity_unavailable"
    end
    local unique, targets = {}, {}
    for _, goal in ipairs(goals) do
        if not positive(goal) or goal >= 999999999 then return nil, "invalid_target" end
        if not unique[goal] then
            targets[#targets + 1] = math.tointeger(goal)
            unique[goal] = true
        end
    end
    if #targets == 0 or #targets > 64 then return nil, "invalid_target_count" end
    local batch = #targets > 1 or (options and options.batch)
    local mode = batch and "batch" or "full"
    local quote_from = options and options.quote_from
    -- 询价只改变有向路线的起点；邮箱归属始终按主控所在的真实地图核验。
    if quote_from ~= nil then
        if not positive(quote_from) or quote_from >= 999999999 then return nil, "invalid_target" end
        if batch or #goals ~= 1 then return nil, "invalid_target_count" end
        mode = ("quote\t%d"):format(quote_from)
    end
    local memory = context.state
    memory.route_query_seq = (memory.route_query_seq or 0) + 1
    local state = {
        path = (memory.bot_root or "/work/bot") .. "/agent-routes",
        instance = world.instance_id, session = context.tick.script_id, character = actor.id,
        generation = world.scene_generation, map_id = map_id, goals = targets, quote_from = quote_from,
        expires = os.time() + 90, deadline = context.tick.time + 90,
    }
    state.header = ("R1\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%s\t%s"):format(
        state.instance, state.session, state.character, state.generation, map_id, state.expires,
        memory.route_query_seq, mode, table.concat(targets, "\t"))
    local path = state.path .. ".request"
    local file = io.open(path .. ".tmp", "wb")
    if not file then return nil, "route_request_failed" end
    local written = file:write(state.header, "\n")
    local closed = file:close()
    if not written or not closed then return nil, "route_request_failed" end
    -- Wine 的 rename 不覆盖现有文件；新命令取代本主控之前的唯一一单。
    if not os.rename(path .. ".tmp", path) then
        if not os.remove(path) or not os.rename(path .. ".tmp", path) then return nil, "route_request_failed" end
    end
    return state
end

function M.cancel(state)
    state.reason = "route_cancelled"
    if current(state) then os.remove(state.path .. ".request") end
end

local function coordinates(text)
    local points = {}
    if text == "" then return points end
    for pair in (text .. ";"):gmatch("([^;]*);") do
        local x, y = pair:match("^(%-?%d+),(%-?%d+)$")
        if not x then return end
        points[#points + 1] = {tonumber(x), tonumber(y)}
    end
    return points
end

-- G 开始一个目标的普通路线，T 切换到一个传送候选，L 为紧随其后的有向门户。
local function parse(text, state)
    if not text or text:sub(-1) ~= "\n" then return end
    local reason = text:match("^error\t([%w_]+)\n$")
    if reason then return nil, reason end
    local by_goal, index = {}, 0
    local goal, entry, candidate, legs, from
    local function finish()
        if not legs then return true end
        if candidate then
            candidate.hops = #legs
        elseif #legs == 0 then
            return true
        else
            entry.routes[1] = legs
        end
        return from == goal
    end
    local lines = text:gmatch("([^\n]*)\n")
    for line in lines do
        if line:sub(1, 2) == "L\t" then
            local a, b, name, exit, receiver = line:match("^L\t(%d+)\t(%d+)\t([^\t]*)\t([^\t]*)\t([^\t]*)$")
            if not legs or not a or tonumber(a) ~= from then return end
            local source, target = coordinates(exit), coordinates(receiver)
            if not source or not target then return end
            legs[#legs + 1] = {from = from, to = tonumber(b), portal = name, portal_at = source, receiver_at = target}
            from = tonumber(b)
        elseif not finish() then
            return
        elseif line == "end" then
            if index == #state.goals and not lines() then return by_goal end
            return
        elseif line:sub(1, 2) == "G\t" then
            index = index + 1
            goal = tonumber(line:match("^G\t(%d+)$"))
            if not goal or state.goals[index] ~= goal then return end
            entry = {routes = {}, teleports = {}}
            by_goal[goal] = entry
            candidate, legs, from = nil, {}, state.quote_from or state.map_id
        else
            local id, price, category = line:match("^T\t(%d+)\t(%d+)\t(%a+)$")
            if not entry or not id or (category ~= "town" and category ~= "leveling"
                and category ~= "boss" and category ~= "activity") then return end
            legs, from = {}, tonumber(id)
            candidate = {map_id = from, price = tonumber(price), category = category, remaining = legs}
            entry.teleports[#entry.teleports + 1] = candidate
        end
    end
end

-- 成功返回按目标地图号索引的 route.plan 选项。未到时返回 nil, "pending"；其他原因为终态。
function M.poll(context, state)
    if state.reason then return nil, state.reason end
    if not owns(context, state) then
        state.reason = "route_owner_changed"
    elseif context.tick.time >= state.deadline or os.time() >= state.expires then
        state.reason = "route_timeout"
    elseif not current(state) then
        state.reason = "route_cancelled"
    else
        if state.result then return state.result end
        local file = io.open(state.path .. ".result", "rb")
        if not file then return nil, "pending" end
        local header = file:read("*l")
        local text = header == state.header and file:read("*a")
        file:close()
        if header ~= state.header then return nil, "pending" end
        local result, reason = parse(text, state)
        if result then
            state.result = result
            return result
        end
        state.reason = reason or "invalid_route_response"
    end
    if current(state) then os.remove(state.path .. ".request") end
    return nil, state.reason
end

return M
