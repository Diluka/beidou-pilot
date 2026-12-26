-- 仅报告本端实读和当前可用的队友事实。不发布许可、技能意图或分区建议。
local defaults = require("defaults")
local effects = require("lib.observation.effects")
local M = {}

-- 同一秒内两端发布相位不同，永远向上取整一秒会让早上报的一端持续失明。
-- 跨秒前最后一拍给出秒边界的下界；只用它收紧当前时间上界，首次读数仍取整秒。
function M.wall(state, now, second)
    if second ~= state.support_second then
        state.support_boundary = second == (state.support_second or second) + 1 and state.support_tick or nil
        state.support_second = second
    end
    state.support_tick = now
    local start = state.support_boundary
    local offset = start and math.ceil((now - start) * 1000) + 1 or 1000
    return second * 1000 + math.min(1000, offset)
end

function M.local_state(ctx, world, sample)
    local c = ctx.game.character
    local last = ctx.state.recovery_sample
    ctx.state.recovery_sample = nil
    if sample.policy ~= "auto" or sample.party_status ~= "joined" or not world.ready or not c
        or c.id ~= sample.character_id or c.hp == 0 then return end
    local result = {activity = ctx.state.support_activity}
    if c.hp and c.max_hp and c.mp and c.max_mp and c.hp > 0 and c.hp <= c.max_hp and c.mp >= 0 and c.mp <= c.max_mp then
        result.hp, result.max_hp, result.mp, result.max_mp = c.hp, c.max_hp, c.mp, c.max_mp
        -- 只在实际发布时观察自己。首次跨过吃药线不能代表自救不足；不等同伴回复，也不改变用药。
        local request = ctx.state.agent_manager and ctx.state.agent_manager.active_request
        if result.activity == "hunt" and request and request.kind == "hunt" and request.hp_floor
            and sample.request_id and request.request_id == sample.request_id and c.hp < c.max_hp * defaults.pot_hp / 100 then
            local now = ctx.tick.time
            if last and last.request == sample.request_id and last.scene == world.scene_generation
                and last.map == world.map_id and last.actor == c.id and last.party == sample.party_id
                and last.generation == sample.party_generation and last.maximum == c.max_hp
                and last.seq + 1 == sample.sample_seq and now > last.at and now - last.at < 2.5
                -- 同样一段净损失再来一次就会触及本人停猎线。微小波动不等于需要救援。
                and c.hp < last.hp and c.hp - (last.hp - c.hp) <= c.max_hp * request.hp_floor then
                result.pressure = true
            end
            ctx.state.recovery_sample = {request = sample.request_id, scene = world.scene_generation, map = world.map_id,
                actor = c.id, party = sample.party_id, generation = sample.party_generation, maximum = c.max_hp,
                seq = sample.sample_seq, at = now, hp = c.hp}
        end
    end
    local observed = effects.states(c)
    if observed then
        local rows = {}
        for _, row in pairs(observed) do
            if #rows == 32 then return result end
            -- 原生缓存不按时长清除的属性仍受本份上报原截止约束。
            if row.remaining_ms == 0 then row.remaining_ms = nil end
            rows[#rows + 1] = row
        end
        result.states = rows
    end
    return result
end

local function integer(text)
    local n = math.tointeger(text)
    if n and tostring(n) == text then return n end
end

local function fields(line, size)
    local parts = {}
    for value in line:gmatch("[^ ]+") do parts[#parts + 1] = value end
    if #parts == size and table.concat(parts, " ") == line then return parts end
end

-- remaining_ms 属于对方采样时刻。墙钟只精确到秒，按当前秒上界扣除传输时间，
-- 跨过预计结束时刻只能说未知，不能由此推导缺失、被驱散或需要重补。
local function states(text, age)
    local result = {}
    if text == "0" then return result end
    local count = 0
    for row in (text .. ";"):gmatch("([^;]*);") do
        count = count + 1
        local stat, disease, value, source, remaining = row:match("^([A-Za-z][A-Za-z0-9_]*),([01]),([%d-]+),([%d-]+),([%d-]+)$")
        if not stat or #stat > 48 or count > 32 or value ~= "-" and not integer(value)
            or source ~= "-" and not integer(source) or remaining ~= "-" and not integer(remaining) then return end
        local key = (disease == "1" and "disease:" or "buff:") .. stat
        local duration = integer(remaining)
        if result[key] or duration and duration <= age then return end
        result[key] = {stat = stat, disease = disease == "1", value = integer(value), source = integer(source),
            remaining_ms = duration and duration - age}
    end
    return result
end

local function peer(row, wall, expiry)
    local pressure = row:match("^(.+) pressure$")
    row = pressure or row
    local f = fields(row, 16)
    if not f or f[1] ~= "peer" or not f[3]:match("^[%w_.:-]+$")
        or f[11] ~= "idle" and f[11] ~= "hunt" and f[11] ~= "busy" then return end
    for _, i in ipairs({2, 4, 5, 6, 7, 8, 9, 10}) do
        f[i] = integer(f[i])
        if not f[i] or i < 9 and f[i] <= 0 then return end
    end
    if f[7] >= wall or f[8] <= f[7] or f[8] - f[7] > 2500 then return end
    local p = {character_id = f[2], session_id = f[3], scene_generation = f[4], party_generation = f[5],
        sequence = f[6], observed_ms = f[7], expires_ms = math.min(expiry, f[8]), x = f[9], y = f[10], activity = f[11]}
    if f[12] ~= "-" or f[13] ~= "-" or f[14] ~= "-" or f[15] ~= "-" then
        p.hp, p.max_hp, p.mp, p.max_mp = integer(f[12]), integer(f[13]), integer(f[14]), integer(f[15])
        if not p.hp or not p.max_hp or not p.mp or not p.max_mp or p.hp <= 0 or p.hp > p.max_hp
            or p.mp < 0 or p.mp > p.max_mp then return end
        p.missing_hp = p.max_hp - p.hp
    end
    if pressure then
        if p.activity ~= "hunt" or not p.missing_hp or p.missing_hp == 0 then return end
        p.pressure = true
    end
    p.states = states(f[16], wall - p.observed_ms)
    return p
end

-- 主控发布与行动前均读取本拍原子投影。每次从空结果重建，不让离场或关协同前的样本复活。
function M.receive(ctx, world, sample, root, now, wall, own)
    local state = ctx.state
    local seq = sample.sample_seq
    local function unavailable(reason)
        state.support_floor = seq
        state.support_sources = nil
        return {reason = reason}
    end
    if sample.policy ~= "auto" then return unavailable("disabled") end
    if not own then return unavailable("local_unavailable") end
    if not sample.players_complete or not sample.visible_ids then return unavailable("visibility_unknown") end
    local visible, members, report, floors = {}, {}, {}, {}
    for _, id in ipairs(sample.visible_ids) do visible[id] = (visible[id] or 0) + 1 end
    for _, id in ipairs(sample.party_member_ids) do
        if id ~= sample.character_id then
            members[id] = true
            floors[id] = visible[id] ~= 1 and seq or state.peer_floors and state.peer_floors[id]
            report[tostring(id)] = {reason = visible[id] == 1 and "no_fresh_report" or "not_visible"}
        end
    end
    state.peer_floors = floors
    local file = io.open(root .. "/support.conf", "rb")
    if not file then return unavailable("no_projection") end
    local text = file:read(16385)
    file:close()
    if not text then return unavailable("withdrawn") end
    if #text > 16384 or text:sub(-1) ~= "\n" then return unavailable("invalid") end
    local lines = text:gmatch("([^\n]*)\n")
    local h = fields(lines(), 9)
    if not h or h[1] ~= "v1" or h[2] ~= ctx.tick.script_id or integer(h[3]) ~= sample.character_id
        or integer(h[4]) ~= world.map_id or integer(h[5]) ~= world.scene_generation
        or integer(h[6]) ~= sample.party_id or integer(h[7]) ~= sample.party_generation then
        return unavailable("identity_changed")
    end
    local basis, expiry = integer(h[8]), integer(h[9])
    if not basis or basis < (state.support_floor or 1) or basis >= seq then return unavailable("stale_sequence") end
    if not expiry or expiry <= wall or expiry > wall + 2500 then return unavailable("expired") end
    if basis ~= state.support_basis then
        state.support_basis, state.support_deadline = basis, now + (expiry - wall) / 1000
    end
    if now >= state.support_deadline then return unavailable("expired") end
    state.support_floor = basis
    -- 行动前重读可能早于下一次主控发布。只记已通过互见和时效检查的来源，不因本端 ACK 换号延长机会。
    local sources = {}
    for line in lines do
        local p = peer(line, wall, expiry)
        if not p or not members[p.character_id] or p.session_id == ctx.tick.script_id then return unavailable("invalid") end
        local id = p.character_id
        members[id] = nil
        if visible[id] == 1 and basis >= (floors[id] or 1) then
            report[tostring(id)] = p.expires_ms > wall and p or {reason = "expired"}
            if p.expires_ms > wall then sources[#sources + 1] = (p.states and "+" or "-") .. line end
        end
    end
    state.support_sources = table.concat(sources, "\n")
    return {sample_seq = basis, expires_ms = expiry, peers = report}
end

return M
