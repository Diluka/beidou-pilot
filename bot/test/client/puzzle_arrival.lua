local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")

-- 亲历城内入场与前一关开门。名册始终完整，只有本人先进入新场景。
local function arrive(map, actor, x, y, three)
    local c = kpq.city({ actor_id = actor })
    if not three then
        c.character.party.member_ids = { 21, 33, 42, 71 }
        table.insert(c.scene.players, { character_id = actor == 21 and 42 or 21, name = "队友乙", x = 90, y = 110 })
    end
    c:advance(300)
    c.scene.party_events.clear = true
    c:enter(103000800, 716, 115)
    for stage = 103000801, map do
        c:advance(300)
        assert(c:session("lib.kpq.run").return_reason.clear)
        if stage == map then
            c.scene.party_events.clear = false
            c.scene.players = {}
            c.scene.players_complete = false
            local pose = c.character.physics
            pose.x, pose.y, pose.on_ground, pose.update_id = x, y, true, 1
            c:enter(stage, x, y)
        else
            c:enter(stage, 100, 100)
        end
    end
    c:advance(300)
    return c
end

local function place(c, x, y)
    local a, pose = c.character, c.character.physics
    a.x, a.y = x, y
    pose.x, pose.y, pose.update_id = x, y, pose.update_id + 1
end

-- 四人局：第一名队员在猫台关只看到队长，两位同伴还留在上一关。
do
    local c = arrive(103000802, 21, -235, 525)
    assert(c.held[1] == "right", "先到者不应停在猫台关入口等人")
    local session = c:session("lib.kpq.run")
    assert(session.return_reason.phase == "position_1" and not session.return_reason.all)
    local chats = c:count("party")
    c.scene.players_complete = true
    c.scene.players = { { character_id = 71, name = "队长", x = 1186, y = -75 } }
    place(c, 678, -135)
    c:advance(61000)
    assert(
        c:session(session.id).status == "running" and #c.held == 0,
        "已经站好，不能因队友迟到一分钟退出"
    )
    assert(c:count("party") == chats and c:count("npc_talk") == 0)
    table.insert(c.scene.players, { character_id = 42, name = "队友乙", x = 1028, y = -135 })
    c:advance(1200)
    assert(c:count("party") == chats and #c.held == 0)
    table.insert(c.scene.players, { character_id = 33, name = "队友", x = 861, y = -75 })
    c:advance(400)
    assert(c:count("party") == chats, "最后一人刚出现，不能立刻报站稳")
    assert(c:expect("party", chats + 1, 2500).text:find("大家站稳了", 1, true))
end

-- 绳子关和木桶关也按整队位次分配，即使此时看不到排在自己前面的两位队友。
for _, step in ipairs({ { 103000801, 100, 100, "left", "position_4" }, { 103000803, 927, -75, "right", "position_6" } }) do
    local c = arrive(step[1], 42, step[2], step[3])
    local session = c:session("lib.kpq.run")
    assert(session.return_reason.phase == step[5] and not session.return_reason.all and c.held[1] == step[4])
    c.character.party.generation = 3
    c:advance(500)
    c:expect_failure(session.id, "kpq_identity_changed")
    assert(not c:session("lib.kpq.run") and c:session(session.id).control_released and #c.held == 0)
end

-- 三人局：晚到的玩家队长站到原先给本人的位置，按实际占位让出，不和队长挤同一台。
do
    local c = arrive(103000802, 21, -235, 525, true)
    assert(c:session("lib.kpq.run").return_reason.phase == "position_1")
    place(c, 678, -135)
    c:advance(500)
    assert(#c.held == 0)
    c.scene.players_complete = true
    c.scene.players = { { character_id = 71, name = "队长", x = 678, y = -135 } }
    c:advance(300)
    assert(c:session("lib.kpq.run").return_reason.phase == "position_3" and c.held[1] == "right")
end

-- 机器人队长也能先走到克鲁特旁，不能在缺员时发起机关对话。
do
    local c = kpq.leader()
    c.scene.party_events.clear = true
    c:advance(300)
    local peers = c.scene.players
    c.scene.players, c.scene.party_events.clear = {}, false
    c:enter(103000801, 100, 100)
    c:advance(300)
    assert(c.held[1] == "left" and c:session("lib.kpq.run").return_reason.phase == "position_0")
    c.character.x = -348
    c:advance(1000)
    assert(#c.held == 0 and c:count("npc_talk") == 1, "只应有城内报名对话")
    c.scene.players = peers
    assert(c:expect("npc_talk", 2).npc_id == 9020001)
end
