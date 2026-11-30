local M = {}

local thresholds = {
    [100] = 30,
    [200] = 30,
    [300] = 30,
    [400] = 30,
    [500] = 30,
    [110] = 70,
    [120] = 70,
    [130] = 70,
    [210] = 70,
    [220] = 70,
    [230] = 70,
    [310] = 70,
    [320] = 70,
    [410] = 70,
    [420] = 70,
    [510] = 70,
    [520] = 70,
    [111] = 120,
    [121] = 120,
    [131] = 120,
    [211] = 120,
    [221] = 120,
    [231] = 120,
    [311] = 120,
    [321] = 120,
    [411] = 120,
    [421] = 120,
    [511] = 120,
    [521] = 120,
}

local routes = {
    hero = { 100, 110, 111, 112 },
    paladin = { 100, 120, 121, 122 },
    ["dark-knight"] = { 100, 130, 131, 132 },
    ["fire-poison"] = { 200, 210, 211, 212 },
    ["ice-lightning"] = { 200, 220, 221, 222 },
    bishop = { 200, 230, 231, 232 },
    bowmaster = { 300, 310, 311, 312 },
    marksman = { 300, 320, 321, 322 },
    ["night-lord"] = { 400, 410, 411, 412 },
    shadower = { 400, 420, 421, 422 },
    buccaneer = { 500, 510, 511, 512 },
    corsair = { 500, 520, 521, 522 },
}

local function target_job(job, template)
    local chain = routes[template]
    if not chain then return nil end
    for index = 1, #chain - 1 do
        if chain[index] == job then return chain[index + 1] end
    end
end

local function read_values(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local values = {}
    for line in file:lines() do
        local key, value = line:match("^([%w_]+)=(.*)$")
        if not key or values[key] ~= nil then
            file:close()
            return nil
        end
        values[key] = value
    end
    file:close()
    return values
end

local function clean(value)
    if value == nil then return "" end
    if type(value) == "number" and value % 1 == 0 then return string.format("%.0f", value) end
    return tostring(value):gsub("[\r\n]", " ")
end

local function xor_byte(value, byte)
    local left, right, result, bit = value % 256, byte, 0, 1
    for _ = 1, 8 do
        if left % 2 ~= right % 2 then result = result + bit end
        left, right, bit = math.floor(left / 2), math.floor(right / 2), bit * 2
    end
    return value - value % 256 + result
end

local function fnv_multiply(value)
    local low, high = value % 65536, math.floor(value / 65536)
    local low_product = low * 403
    local next_low = low_product % 65536
    local carry = math.floor(low_product / 65536)
    local next_high = (high * 403 + low * 256 + carry) % 65536
    return next_high * 65536 + next_low
end

local function write_atomic(path, temporary, fields)
    local file = io.open(temporary, "w")
    if not file then return false, "handover_open_failed" end
    for _, field in ipairs(fields) do
        if not file:write(field[1], "=", clean(field[2]), "\n") then
            file:close()
            os.remove(temporary)
            return false, "handover_write_failed"
        end
    end
    if not file:close() then
        os.remove(temporary)
        return false, "handover_close_failed"
    end
    if not os.rename(temporary, path) then
        os.remove(temporary)
        return false, "handover_publish_failed"
    end
    return true
end

local function persist(root, handover)
    local path = root .. "/advancement/handover.conf"
    local temporary = root .. "/advancement/handover." .. handover.id .. ".tmp"
    local fields = {
        { "schema", handover.schema },
        { "id", handover.id },
        { "session_id", handover.session_id },
        { "character_id", handover.character_id },
        { "from_job", handover.from_job },
        { "from_level", handover.from_level },
        { "mode", handover.mode },
        { "target", handover.target },
        { "map_id", handover.map_id },
        { "created_ms", handover.created_ms },
        { "skill_template", handover.skill_template },
        { "config_fingerprint", handover.config_fingerprint },
    }
    if handover.target_job then fields[#fields + 1] = { "target_job", handover.target_job } end
    if handover.hunt_plan_fingerprint then
        fields[#fields + 1] = { "hunt_plan_fingerprint", handover.hunt_plan_fingerprint }
    end
    if handover.route_fingerprint then fields[#fields + 1] = { "route_fingerprint", handover.route_fingerprint } end
    if handover.blocked_reason then fields[#fields + 1] = { "blocked_reason", handover.blocked_reason } end
    local ok, reason = write_atomic(path, temporary, fields)
    handover.written, handover.write_error = ok, reason
    return ok, reason
end

function M.due(character)
    if type(character) ~= "table" then return false end
    local job, level = character.job, character.level
    local threshold = type(job) == "number" and thresholds[job] or nil
    return threshold ~= nil and type(level) == "number" and level >= threshold, threshold
end

function M.route_fingerprint(path)
    local file = io.open(path, "rb")
    if not file then return nil, "travel_route_unavailable" end
    local content = file:read("*a")
    file:close()
    if type(content) ~= "string" then return nil, "travel_route_unavailable" end
    local hash = 2166136261
    for index = 1, #content do
        hash = fnv_multiply(xor_byte(hash, content:byte(index)))
    end
    return string.format("%08x", hash)
end

function M.begin(ctx, world, blocked_reason)
    local root = ctx.state and ctx.state.bot_root or "/work/bot"
    local bot = ctx.state and ctx.state.bot or {}
    local config_fingerprint = M.route_fingerprint(root .. "/config.conf") or "absent"
    local route_fingerprint, hunt_plan_fingerprint
    if bot.mode == "hunt" then
        hunt_plan_fingerprint = M.route_fingerprint(root .. "/plan.conf") or "absent"
    elseif bot.mode == "travel" then
        route_fingerprint = M.route_fingerprint(root .. "/route.summon.json")
        if not route_fingerprint then
            blocked_reason = blocked_reason and blocked_reason .. "+travel_route_unavailable"
                or "travel_route_unavailable"
        end
    end
    local character = world.character or {}
    local skill_template = tostring((bot.config or {}).skill_template or "auto")
    local session_id = tostring(ctx.tick and ctx.tick.script_id or "")
    local id = string.format(
        "%s-%s-%s",
        session_id:gsub("[^%w_-]", "_"),
        clean(character.job or "unknown"),
        clean(character.level or "unknown")
    )
    local handover = {
        schema = 1,
        id = id,
        session_id = session_id,
        character_id = character.id,
        from_job = character.job,
        from_level = character.level,
        mode = bot.mode,
        target = bot.target,
        map_id = world.map_id,
        created_ms = os.time() * 1000,
        skill_template = skill_template,
        target_job = target_job(character.job, skill_template),
        config_fingerprint = config_fingerprint,
        hunt_plan_fingerprint = hunt_plan_fingerprint,
        route_fingerprint = route_fingerprint,
        blocked_reason = blocked_reason,
    }
    local ok, reason = persist(root, handover)
    return handover, reason
end

function M.retry(ctx, handover)
    local root = ctx.state and ctx.state.bot_root or "/work/bot"
    return persist(root, handover)
end

function M.pending(ctx)
    local root = ctx.state and ctx.state.bot_root or "/work/bot"
    local values = read_values(root .. "/advancement/handover.conf")
    if not values then return nil end
    local handover = {
        schema = tonumber(values.schema),
        id = values.id,
        session_id = values.session_id,
        character_id = tonumber(values.character_id),
        from_job = tonumber(values.from_job),
        from_level = tonumber(values.from_level),
        mode = values.mode,
        target = values.target ~= "" and values.target or nil,
        map_id = tonumber(values.map_id),
        created_ms = tonumber(values.created_ms),
        skill_template = values.skill_template,
        target_job = tonumber(values.target_job),
        config_fingerprint = values.config_fingerprint,
        hunt_plan_fingerprint = values.hunt_plan_fingerprint,
        route_fingerprint = values.route_fingerprint,
        blocked_reason = values.blocked_reason,
        written = true,
    }
    if
        handover.schema ~= 1
        or type(handover.id) ~= "string"
        or handover.id == ""
        or type(handover.session_id) ~= "string"
        or handover.session_id == ""
        or not handover.character_id
        or not handover.from_job
        or not handover.from_level
        or not handover.map_id
        or type(handover.mode) ~= "string"
        or (handover.mode == "hunt" and type(handover.hunt_plan_fingerprint) ~= "string")
        or type(handover.config_fingerprint) ~= "string"
        or type(handover.skill_template) ~= "string"
        or handover.skill_template == ""
    then
        return {
            written = false,
            retryable = false,
            blocked_reason = "advancement_handover_invalid",
            write_error = "advancement_handover_invalid",
        }
    end
    return handover
end

function M.resume_guard(ctx)
    local root = ctx.state and ctx.state.bot_root or "/work/bot"
    local gate_path = root .. "/advancement/resume-gate.conf"
    local file = io.open(gate_path, "r")
    if not file then return false end
    file:close()
    local gate = read_values(gate_path)
    if not gate or gate.schema ~= "1" or not gate.id then return true end
    local completed = read_values(root .. "/advancement/resume-complete.conf")
    return not completed
        or completed.schema ~= "1"
        or completed.id ~= gate.id
        or completed.resume_session_id ~= tostring(ctx.tick and ctx.tick.script_id or "")
end

function M.acknowledged(ctx, handover)
    if not handover or handover.written ~= true then return false end
    local root = ctx.state and ctx.state.bot_root or "/work/bot"
    local ack = read_values(root .. "/advancement/ack.conf")
    return ack ~= nil and ack.id == handover.id and ack.session_id == handover.session_id
end

return M
