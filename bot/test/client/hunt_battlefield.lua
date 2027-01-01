local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local function party(x, y)
    local c = Client.new()
    c:manage("hunt", "coordination")
    c.world.facing = "Right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c.character.party = { status = "joined", id = 80, generation = 1, member_ids = { 42, 43 } }
    c.character.movement = { max_speed = 125, max_jump_height = 75 }
    c.character.on_rope, c.character.buffs_status, c.character.buffs = false, "ok", {}
    c.scene.players = { { character_id = 43, x = x, y = y } }
    return c
end

local c = party(140, 80)
local mob = {
    object_id = 8,
    template_id = 100100,
    x = 89,
    y = 100,
    active = true,
    can_fly = false,
    attack_rect = { left = 78, right = 100, top = 70, bottom = 100 },
}
c.scene.monsters = { mob, mob }
c:allow("skill")
c:start()
c:advance(500)
c:command("hunt")
c:expect("skill")
c:advance(1200)

local function publish(sequence, report, version, platform)
    local state = c:read("state.json")
    local seq = assert(state:match('"sample_seq":(%d+)'))
    local now = tonumber(state:match('"ts_ms":(%d+)'))
    local header = ("v1 %s 42 103000000 1 80 1 %d %d\n"):format(c.id, seq, now + 2400)
    local key = ("43 friend 3 9 %d %d %d "):format(sequence, now, now + 2500)
    local peer = c.scene.players[1]
    c:write("support.conf", header .. "peer " .. key .. ("%d %d hunt 100 100 20 30 0\n"):format(peer.x, peer.y))
    local terrain = version or assert(state:match('"terrain_version":"([^"]+)"'))
    local field = ("field %s%s 1 %d %s\n"):format(key, terrain, platform or 2, report)
    c:write("battlefield.conf", header .. field)
    c:wait(function() return c:read("state.json"):match('"sample_seq":(%d+)') ~= seq end)
    return c:read("state.json")
end

-- 同一个对象只算一次。完整现场有分歧时按本地计数，仍保留双方范围。
local state = publish(99, "1,100100,2;2,100100,1 first,goal:2,9,travel,1,0,100,500,1,0")
assert(state:find('"goal_id":"goal:2"') and state:find('"phase":"travel"'))
assert(state:find('"disputed":true,"max":2,"min":1,"source":"42","visible":1', 1, true))
assert(state:find('"rows":[[1,100100,1]]', 1, true) and not state:find('"object_id"'))
c.scene.monsters_complete = false
state = publish(100, "1,100100,3")
assert(state:find('"disputed":true,"max":3,"min":1,"source":"43","visible":3', 1, true))
assert(state:find('"net_visible":{"1":1,"2":-1}', 1, true))
assert(c:expect("release").token == c.calls.skill[1].token)

-- 缺报不能重置水位；旧序、重复行和地形版本不符不能作为远端战场。
assert(not publish(98, "1,100100,5"):find('"source":"43"'))
assert(not publish(99, "1,100100,5"):find('"source":"43"'))
assert(not publish(101, "1,100100,5;1,100100,1"):find('"source":"43"'))
assert(not publish(102, "1,100100,5", "t1-00000000"):find('"source":"43"'))
assert(publish(103, "1,100100,5"):find('"source":"43"'))
c.scene.players = {}
c:advance(1200)
assert(not c:read("state.json"):find('"source":"43"'))
assert(c:count("skill") == 1, "队友报告不能授权本地在列表不完整时攻击")

-- 队友持续报告已到位时，把剩余战力调去远端积压的怪群。
c = party(-80, 100)
c.world.facing, c.character.x = "Left", 0
local nav = c.terrain.navigation
nav.terrain_left, nav.terrain_right, nav.walls, nav.ropes = -1600, 1600, {}, {}
nav.platforms = {
    {
        index = 1,
        left = -1600,
        right = 1600,
        open_left = true,
        open_right = true,
        segments = { -1600, 1600, 100, 100 },
    },
}
for key in pairs(nav.candidates) do
    nav.candidates[key] = {}
end
for i = 1, 8 do
    local x = i == 1 and -104 or 510 + 3 * i
    c.scene.monsters[i] = {
        object_id = i,
        x = x,
        y = 100,
        template_id = 100100,
        active = true,
        can_fly = false,
        attack_rect = { left = x - 12, right = x + 12, top = 50, bottom = 100 },
    }
end
c:allow("move", "skill")
c:start()
c:advance(500)
c:command("hunt")
c:expect("skill")
for seq = 90, 94 do
    state = publish(seq, "1,100100,8 first,goal:2,9,arrived,1,-200,200,0,1,0", nil, 1)
    if seq == 90 then assert(c:count("move") == 0, "单次报告不能确认积压") end
    if c:count("move") > 0 then break end
end
assert(c:expect("move").keys[1] == "right")
local events = c:read("events.jsonl")
assert(events:find('"reason":"redistribute"') and events:find('"new_remaining":7'))
assert(events:find('"selection_basis":"marginal_gain"'))
assert(state:find('"arrived":1,"covered":1,"damage_open":false', 1, true))
assert(state:find('"remaining":7,"targets":7', 1, true))

-- 同一片战场，若队友连续出手伴随血量缓慢下降，覆盖不能当作即将打完。
-- 停止更新血条和出手广播后，即便队友仍在场也应重新比较远端积压。
local pack = c.scene.monsters
c = party(-80, 100)
c.world.facing, c.character.x = "Left", 0
c.terrain.navigation, c.scene.monsters = nav, pack
local target = pack[1]
target.hp_source, target.hp_percent, target.hp_sequence = "server_mob_hp", 100, 1
c.remote_attacks = {
    status = "ok",
    map_id = c.world.map_id,
    scene_generation = 1,
    first_seq = 1,
    last_seq = 0,
    events = {},
}
c:allow("move", "skill")
c:start()
c:advance(500)
c:command("hunt")
c:expect("skill")
c:advance(300) -- 等当前任务的首份战场快照，让相邻两次掉血落在独立调度周期。
local intent = "1,100100,8 first,goal:2,9,arrived,1,-200,200,0,1,0"
for i = 1, 4 do
    target.hp_percent, target.hp_sequence = 100 - 5 * i, i + 1
    c.remote_attacks.last_seq = i
    c.remote_attacks.events[i] = { seq = i, parsed = true, age_ms = 0, character_id = 43 }
    publish(100 + i, intent, nil, 1)
end
assert(c:read("events.jsonl"):find('"reason":"support_here"'), "有慢怪证据时应保留支援价值")
assert(c:count("move") == 0, "慢怪仍在接战，不能因已覆盖撤离")
publish(105, intent, nil, 1)
c:wait(function() return c:read("events.jsonl"):find('"reason":"confirm_backlog"') end)
c:advance(500) -- 下一份报告尚未发布，前一份已过期，不能单凭旧报告改道。
assert(c:count("move") == 0)
for i = 106, 110 do
    publish(i, intent, nil, 1)
    if c:count("move") > 0 then break end
end
assert(c:expect("move").keys[1] == "right", "慢怪证据过期后应恢复比较积压")
assert(c:read("events.jsonl"):find('"reason":"redistribute"'), "应由后续独立报告确认重选")

-- 明确撤回或超出确认窗后，不能用此前的积压证据凑够两份；新报告要从头确认。
for _, gap in ipairs({ "withdrawn", "expired" }) do
    c = party(-80, 100)
    c.world.facing, c.character.x = "Left", 0
    c.terrain.navigation, c.scene.monsters = nav, pack
    c:allow("move", "skill")
    c:start()
    c:advance(500)
    c:command("hunt")
    c:expect("skill")
    c:advance(300)
    publish(201, intent, nil, 1)
    c:wait(function() return c:read("events.jsonl"):find('"reason":"confirm_backlog"') end)
    if gap == "withdrawn" then
        c:write("support.conf", "")
        c:write("battlefield.conf", "")
        c:advance(1000)
    else
        c:advance(2600)
    end
    publish(202, intent, nil, 1)
    c:wait(function()
        local _, count = c:read("events.jsonl"):gsub('"reason":"confirm_backlog"', "")
        return count >= 2 or c:count("move") > 0
    end)
    assert(c:count("move") == 0, gap)
    publish(203, intent, nil, 1)
    assert(c:expect("move").keys[1] == "right", gap)
end

-- 同层队友在加持范围外时只做短移；撤回报告后不能继续追旧位置。
c = party(325, 100)
c:manage("hunt", "coordination", "buffs")
c.world.instance_id = "mock-client"
c.character.job, c.character.level = 231, 80
c.character.skills["2301004"] = { level = 20, resource = { mpCon = 20 } }
c.terrain.navigation = nav
c:write("agent-condition.tsv", "1\t1\n2301004\t20\tmpCon=20\ttime=200\tpdd=20\tmdd=20\tacc=20\teva=20\n")
for _, stat in ipairs({ "WDEF", "MDEF", "ACC", "AVOID" }) do
    table.insert(c.character.buffs, { stat = stat, value = 20, buff_id = 2301004, remaining_ms = 150000 })
end
c:allow("move")
c:start()
c:advance(500)
c:command("hunt")
c:advance(1200)
assert(c:count("move") == 0)
publish(90, "-", nil, 1)
assert(c:expect("move").keys[1] == "right")
c:write("support.conf", "")
c.scene.players = {}
assert(#c:expect("move", 2).keys == 0)
c:advance(1200)
events = c:read("events.jsonl")
assert(events:find('"skill":2301004') and events:find('"reason":"support_position"'))
assert(c:count("move") == 2 and #c.held == 0)
