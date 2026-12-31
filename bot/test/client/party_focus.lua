local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")

local function mob(id, x, y, template)
    return {
        object_id = id,
        template_id = template or 100100,
        x = x,
        y = y,
        active = true,
        can_fly = false,
        hp_source = "server_mob_hp",
        hp_percent = 100,
        hp_sequence = 1,
        attack_rect = { left = x - 12, right = x + 12, top = y - 30, bottom = y },
    }
end

local function prepare(c)
    c:allow("skill")
    c.world.facing = "Right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c.remote_attacks = {
        status = "ok",
        map_id = c.world.map_id,
        scene_generation = c.world.scene_generation,
        first_seq = 1,
        last_seq = 0,
        events = {},
    }
end

local function shot(c, who, hp)
    local feed = c.remote_attacks
    local i = feed.last_seq + 1
    feed.last_seq = i
    feed.events[i] = { seq = i, character_id = who, parsed = true, age_ms = 0 }
    if hp then
        local m = c.scene.monsters[2]
        m.hp_sequence, m.hp_percent = m.hp_sequence + 1, hp
    end
end

local function last(c)
    local id
    for line in (c:read("events.jsonl") or ""):gmatch("[^\n]+") do
        if line:find('"type":"agent/combat/attack"', 1, true) then id = line:match('"target_id":(%d+)') end
    end
    return tonumber(id)
end

local function start(mode, self, peer, list, x)
    local c = Client.new()
    c:manage("hunt")
    prepare(c)
    c.character.id = self
    c.character.x = x or c.character.x
    c.character.party = { status = "joined", id = 73, generation = 1, leader_id = 42, member_ids = { 42, 71 } }
    c.scene.players = { { character_id = peer, x = 95, y = 100 } }
    if x then
        -- 队长编号夹在两名战斗成员之间，但距离两只怪都很远，不应占用战场分散位次。
        c.character.party.leader_id, c.character.party.member_ids = 57, { 42, 57, 71 }
        c.scene.players[2] = { character_id = 57, x = 960, y = 100 }
    end
    c.scene.monsters = list or { mob(1, 60, 100), mob(2, 89, 100) }
    c:start()
    c:advance(500)
    if mode == "hunt" then
        c:command("hunt", { map_id = c.world.map_id, mob_ids = "100100" })
    else
        c:command("combat", {
            mode = mode,
            map_id = c.world.map_id,
            region_left = 0,
            region_top = 0,
            region_right = 250,
            region_bottom = 200,
        })
    end
    if x then
        c:allow("move")
        c:wait(function() return c:count("skill") > 0 or c:count("move") > 0 end)
    else
        c:expect("skill")
    end
    return c
end

-- 同时可打的两只怪，只有较远者伴随同队反复出手、连续掉血且仍需较久时才改打它。
for _, mode in ipairs({ "hunt", "area_continuous", "area_single" }) do
    local c = start(mode, 42, 71)
    assert(last(c) == 1, mode)
    c:advance(400)
    shot(c, 71, 95)
    c:advance(750)
    assert(last(c) == 1, "一次掉血无法估算速度")
    shot(c, 71, 90)
    c:advance(1100)
    assert(last(c) == (mode == "area_single" and 1 or 2), mode .. " 集火与单次锁定")
    if mode ~= "area_single" then
        c:advance(2200)
        assert(last(c) == 1, "缓存未更新，恢复就近选择")
    end
end

for _, reason in ipairs({ "stranger", "stale", "quick", "far", "gap", "incomplete", "type", "outside", "blind" }) do
    local x = reason == "outside" and 950 or reason == "blind" and 25 or 89
    local m = mob(2, x, 100, reason == "type" and 100101 or 100100)
    local c = start("hunt", 42, 71, { mob(1, 60, 100), m })
    c.scene.players[1].x = x
    c:advance(400)
    local who = reason == "stranger" and 9 or 71
    shot(c, who, reason == "quick" and 60 or 95)
    c:advance(750)
    if reason == "far" then c.scene.players[1].y = 900 end
    if reason == "gap" then m.hp_sequence = m.hp_sequence + 1 end
    if reason == "incomplete" then c.scene.players_complete = false end
    if reason == "stale" then
        m.hp_sequence, m.hp_percent = m.hp_sequence + 1, 90
    else
        shot(c, who, reason == "quick" and 10 or 90)
    end
    c:advance(1100)
    assert(last(c) == 1, reason)
end

-- 两端都朝右起步；一端转身，另一端直接出手。调换列表顺序、目标轻微移动也不来回转身。
local function side(self, peer)
    local right, left = mob(1, 95, 100), mob(2, 5, 100)
    local c = start("hunt", self, peer, self < peer and { right, left } or { left, right }, 50)
    local turn = c:count("move") > 0
    if turn then
        assert(c:count("skill") == 0 and c.calls.move[1].keys[1] == "left")
        c.world.facing = "Left"
    end
    assert(c:expect("skill").skill_id == 2001005)
    for i = 1, 6 do
        c.scene.monsters = { c.scene.monsters[2], c.scene.monsters[1] }
        right.x, left.x = 94 + i % 2, 4 + i % 2
        c:advance(200)
    end
    assert(last(c) == (turn and 2 or 1) and c:count("skill") == 1)
    for _, move in ipairs(c.calls.move or {}) do
        assert(not move.keys[1] or move.keys[1] == "left")
    end
    return turn
end
assert(side(42, 71) ~= side(71, 42))

-- 预计很快清掉的左怪超过预计时间仍存活，原目标退场时应重新纳入同档选择。
local function overdue(self, peer)
    local c = start("hunt", self, peer, { mob(1, 95, 100) }, 50)
    c.scene.monsters[2] = mob(2, 5, 100)
    c:advance(400)
    shot(c, peer, 60)
    c:advance(750)
    shot(c, peer, 5)
    c:advance(300)
    assert(c:count("move") == 0)
    c.scene.monsters[1] = mob(3, 95, 100)
    c:advance(400)
    return c:count("move") > 0 and c.calls.move[1].keys[1] == "left"
end
assert(overdue(42, 71) ~= overdue(71, 42))

-- 更远的慢怪在身后。转身应由移动执行体完成，不能只改攻击记录里的目标号。
do
    local c = start("hunt", 42, 71, { mob(1, 90, 100) }, 50)
    c:expect("skill")
    c.scene.monsters[2] = mob(2, 5, 100)
    c:advance(400)
    shot(c, 71, 95)
    c:advance(750)
    shot(c, 71, 90)
    assert(c:expect("move").keys[1] == "left")
    c.world.facing = "Left"
    c:expect("skill", 2)
    c:advance(1000)
    assert(last(c) == 2)
end

-- 血条完全不可见时，队友持续出手且附近只有同一只存活怪，才给这次原地窗口弱提示。
do
    local c = start("hunt", 42, 71)
    local m = c.scene.monsters[2]
    m.hp_sequence, m.hp_percent, m.hp_source = nil, nil, nil
    c.scene.players[1].x = 430
    for _ = 1, 2 do
        c:advance(1100)
        shot(c, 71)
        assert(last(c) == 1)
    end
    c:advance(1100)
    assert(last(c) == 1)
    shot(c, 71)
    c:advance(1100)
    assert(last(c) == 2)
end

-- 废都首关：原本朝右可打；左侧同台慢怪出现两次连续进度，实际转身后才允许再出手。
for _, melee in ipairs({ false, true }) do
    local c = kpq.enter({ condition = melee and "1\t1\n1001004\t1\tmpCon=4\tdamage=108\n" or nil })
    kpq.page(c, "收集与战士首次转职所需最低等级相同数量的通行证。")
    prepare(c)
    c.character.x, c.character.y = -160, -346
    c.scene.players[1].x, c.scene.players[1].y = -310, -346
    c.scene.monsters = { mob(1, -100, -346, 9300001), mob(2, -290, -346, 9300001) }
    if melee then
        c.character.job, c.character.magic_origin_is_caster = 100, nil
        c.character.on_rope, c.character.buffs_status, c.character.buffs = false, "ok", {}
        c.character.skills = { ["1001004"] = { level = 1, resource = { mpCon = 4, damage = 108 } } }
        c.inventory.equipped = { { slot = -11, item_id = 1302000 } }
        c.character.x = -220
        c.scene.monsters = { mob(1, -190, -346, 9300001), mob(2, -285, -346, 9300001) }
    end
    c:expect("skill")
    c:advance(400)
    shot(c, 33, 95)
    c:advance(750)
    assert(c:count("move") == 0)
    shot(c, 33, 90)
    assert(c:expect("move").keys[1] == "left")
    c.world.facing = "Left"
    assert(c:expect("skill", 2).skill_id == (melee and 1001004 or 2001005))
end
