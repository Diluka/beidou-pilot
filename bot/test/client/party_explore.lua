local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")

-- 同一队两个队员从城内入场、各自领题。用原版中绳和左右起跳段核对实际方向，不读内部评分。
local function climb(id, far, shortage, damage, earlier)
    local c = kpq.enter({ actor_id = id, peer_id = 104 - id, leader_id = 52 })
    local a = c.character
    c.scene.players[1].x, c.scene.players[1].y = 320, 110
    kpq.page(c, "收集与战士首次转职所需最低等级相同数量的通行证。")
    if earlier then
        c.inbox = {
            {
                sender = "队长",
                channel = "party",
                text = "这局废都我来自动带队，大家按题收集证书。",
                id = "leading",
                created_ms = c.now,
            },
        }
        c:advance(500)
        assert(c:read("state.json"):find('"bot_leader":true'), c:read("state.json"))
        assert(c:read("state.json"):find('"activity":{"kind":"kpq","phase":"active"}', 1, true))
    end
    a.on_rope, a.on_ground, a.x, a.y, a.physics = true, false, -437, -240, nil
    local left = { object_id = 1, template_id = 9300001, active = true, x = -545, y = -211 }
    local right = { object_id = 2, template_id = 9300001, active = true, x = -183, y = -345 }
    if far then
        right.x, right.y = 100, -571
    end
    c.scene.monsters = id == 51 and { left, right } or { right, left }
    if not far then
        local peer, leader = c.scene.players[1], c.scene.players[2]
        peer.x, peer.y = -437, -124
        if earlier then
            -- 首轮三端实测：队长提前约 17 秒起步，后两人相隔约一秒在绳上选台。
            leader.x, leader.y = -437, -489
            if earlier == "landed" then
                peer.x, peer.y = -495, -251
            elseif earlier == "occupied" then
                -- 实机队长已在右台，另两人刚从同一段中绳上来，不能都把左台当作唯一空位。
                leader.x, leader.y = -288, -342
                peer.y = id == 51 and -189 or -183
            elseif earlier == "climbing" then
                -- 原版三人都在中绳，但先出发的人已爬过两条路线中较低的离绳点，仍在两秒范围内。
                leader.y = -349
                peer.y = id == 51 and -187 or -148
            elseif earlier == "regroup" then
                -- 队长刚回绳，三人临近同一入口但只有两条同档去路，收集者优先互相错开。
                leader.y = -217
                peer.y = -183
            elseif earlier == "crowded" then
                leader.x, leader.y = -288, -342
                peer.x, peer.y = -349, -350
            end
        end
    end
    if damage then
        -- 先在绳底看见同一队友连续出手。到达前就会清掉的怪不值得专程支援。
        a.y = -100
        c.scene.players[1].x, c.scene.players[1].y = 90, -572
        right.hp_source, right.hp_percent, right.hp_sequence = "server_mob_hp", 100, 1
        local feed = {
            status = "ok",
            map_id = c.world.map_id,
            scene_generation = c.world.scene_generation,
            first_seq = 1,
            last_seq = 0,
            events = {},
        }
        c.remote_attacks = feed
        c:advance(300)
        for i = 1, 2 do
            feed.last_seq = i
            feed.events[i] = { seq = i, age_ms = 0, character_id = 104 - id, parsed = true }
            right.hp_percent, right.hp_sequence = 100 - i * damage, i + 1
            c:advance(i == 1 and 900 or 80)
        end
        a.y = -240
    end
    if shortage then
        kpq.stock(c, 10 - shortage)
        c.scene.drops = { { item_id = 4001007, object_id = 84, x = -11, y = -339, landed = true } }
    end
    c:advance(160)
    assert(c.held[1] == "up" and c:count("jump") == 0)
    -- 一旦选定，不会每拍重抽；另一侧出现落券也不打断已经承诺的攀爬。
    if not shortage then
        c.scene.drops = { { item_id = 4001007, object_id = 85, x = -600, y = -218, landed = true } }
    end
    for _, y in ipairs({ -280, -434, -841 }) do
        a.y = y
        c:advance(100)
        if c:count("jump") > 0 then return c.held[1], y end
    end
    error("已过起跳处仍未离绳：" .. table.concat(c:session("lib.kpq.run").log_tail, ";"))
end

local one = climb(51)
local two = climb(53)
assert(one == "left" and two == "right" or one == "right" and two == "left", "同档路线未分散")
assert(climb(51, false, nil, nil, "ahead") ~= climb(53, false, nil, nil, "ahead"), "先行者不能挤掉同批成员")
assert(
    climb(51, false, nil, nil, "climbing") ~= climb(53, false, nil, nil, "climbing"),
    "已经爬过共同入口的先行者不能占掉同批成员的分路位次"
)
assert(climb(51, false, nil, nil, "regroup") ~= climb(53, false, nil, nil, "regroup"), "同批收集者优先错开")
assert(climb(51, false, nil, nil, "landed") == "right", "左台已有队友落脚，优先去空闲的同档台")
assert(
    climb(51, false, nil, nil, "occupied") ~= climb(53, false, nil, nil, "occupied"),
    "同批不能挤向唯一空台"
)
assert(climb(53, false, nil, nil, "crowded") == "left", "独自出发时不去挤队友已经聚集的同档台")
for _, id in ipairs({ 51, 53 }) do
    assert(climb(id, true) == "left", "不得为探索而多爬数层")
    assert(climb(id, true, nil, 5) == "right", "赶得上且能分担较长战斗才值得转往队友处")
    assert(climb(id, true, nil, 40) == "left", "队友已快打完时继续在近台开战")
    assert(climb(id, true, 7) == "left", "单张远券不值得放弃眼前战场")
    local side, y = climb(id, true, 1)
    assert(side == "right" and y == -841, "能收尾时应为最后一张证书走借道路线")
end
