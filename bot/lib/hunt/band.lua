-- 主控完成文件和身份校验。指挥、移动、战斗各自在本拍复核当前 Goal 和租期；
-- 不把另一轮狩猎的约束或已过期指令带回自由狩猎。
local M = {TOPIC = "agent.coord.assignment"}

-- 原生观察和共享事实中的整数可能是浮点数。先归一化，避免把 10.0 拼进签约名单。
local function positive(value)
    local n = type(value) == "number" and math.tointeger(value)
    if n and n > 0 then return n end
end

function M.party(character)
    local sample = {character_id = character and positive(character.id or character.character_id), party_status = "unknown"}
    local party = character and character.party
    if type(party) ~= "table" then return sample end
    sample.party_generation = positive(party.generation)
    if party.status == "none" then sample.party_status = "none" end
    local id = positive(party.id)
    if party.status ~= "joined" or not id or not sample.party_generation or type(party.member_ids) ~= "table" then
        return sample
    end
    local ids, seen = {}, {}
    for i, value in ipairs(party.member_ids) do
        local member = positive(value)
        if not member or seen[member] or i > 6 then return sample end
        ids[i], seen[member] = member, true
    end
    if seen[sample.character_id] then
        sample.party_status, sample.party_id, sample.party_member_ids = "joined", id, ids
    end
    return sample
end

-- 签约的是当前队伍中参与狩猎的子集。按角色号升序确定本人分段，不依赖队伍槽位。
function M.position(a, sample)
    if sample.party_status ~= "joined" or a.character_id ~= sample.character_id or a.party_id ~= sample.party_id
        or a.party_generation ~= sample.party_generation or type(a.participants) ~= "string" then return end
    local previous, count, index = 0, 0, nil
    for raw in (a.participants .. ","):gmatch("([^,]*),") do
        local id = math.tointeger(raw)
        if not id or id <= previous or tostring(id) ~= raw then return end
        local found = false
        for _, member in ipairs(sample.party_member_ids) do
            if member == id then found = true; break end
        end
        if not found then return end
        previous, count = id, count + 1
        if id == sample.character_id then index = count end
    end
    if index and count >= 2 then return index, count end
end

function M.current(env, task)
    local fact = env.read(M.TOPIC)
    local a = fact and fact.value
    if not a or a.phase == "release" or a.request_id ~= task.request_id
        or (task.goal_id and a.goal_id ~= task.goal_id)
        or a.map_id ~= task.map_id or a.scene_generation ~= task.scene_generation then return end
    if (env.real_now or env.now) >= a.deadline then return end
    if a.lease_until_ms and (os.time() + 1) * 1000 >= a.lease_until_ms then return end
    if not M.position(a, M.party(env.character)) then return end
    return a
end

function M.inside(a, x)
    return not a or x ~= nil and x >= a.x_min and (x < a.x_max or a.x_max_inclusive and x == a.x_max)
end

-- 补位只扩展选怪，不扩大站位、探路或清障范围。窄区两条补位带分别向外延伸。
function M.target(a, x, scope)
    if scope ~= "edge" then return M.inside(a, x) end
    if not a or not x then return false end
    return (a.x_min ~= a.terrain_left and x >= a.x_min - a.assist_px and x < a.x_min)
        or (not a.x_max_inclusive and x >= a.x_max and x < a.x_max + a.assist_px)
end

function M.room(a, standable)
    if not a then return standable end
    return function(x, y, tolerance)
        return M.inside(a, x) and (not standable or standable(x, y, tolerance))
    end
end

return M
