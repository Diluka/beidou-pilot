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

-- 读每名角色实际收到的目标，不依赖组合内部编号。最后一位是队长，0 表示留在机关外。
local function formation(c)
    local targets = {}
    for id, spot in pairs(c:session("lib.kpq.run").return_reason.checkpoint.puzzle.targets) do
        targets[tonumber(id)] = math.tointeger(spot)
    end
    local row = {}
    for _, id in ipairs(c.character.party.member_ids) do
        row[#row + 1] = assert(targets[id])
    end
    return table.concat(row, ",")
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
    c:advance(9800)
    assert(c:count("party") == chats, "队长有十秒自行检查，不要催促")
    assert(c:expect("party", chats + 1, 1000).text:find("大家站稳了", 1, true))
    c:advance(11000)
    assert(c:count("party") == chats + 1, "同一轮等待只提醒一次")
end

-- 非指挥队员没有收到任何换组队聊。前两次实际站位都不是预定分工，玩家没等站稳就检查。
do
    local c = arrive(103000802, 42, 1028, -135)
    local a = { character_id = 21, name = "甲", x = 950, y = -195 }
    local b = { character_id = 33, name = "乙", x = 678, y = -135 }
    c.scene.players_complete = true
    c.scene.players = { a, b, { character_id = 71, name = "队长", x = 1186, y = -75 } }
    local function wrong(n)
        c.scene.party_events.wrong = n
        c:advance(100)
        return formation(c)
    end
    assert(wrong(1) == "1,2,3,0", "实际试了右上、左、右，尚未试到当前目标")
    a.x, a.y = 861, -75
    assert(wrong(2) == "2,4,3,0", "换了人也算同一组合，跳过已经试过的 143")
    for i = 3, 12 do
        assert(wrong(i) == "2,4,3,0", "重复检查不消耗新组合")
    end
    b.x, b.y = 755, -120
    assert(wrong(13) == "2,4,3,0", "换位途中只有两个位置有人")
    b.x, b.y = 861, -75
    assert(wrong(14) == "2,4,3,0", "两人挤在同一位置不算三处")
    b.x, b.y = 950, -195
    assert(wrong(15) == "2,5,3,0", "刚进判定区就能换组")
    -- 乙看清了本端漏掉的组合。检查序号和发言人不决定是否接受，重复通报也只跳一次。
    local report = {
        channel = "party",
        sender = "乙",
        text = "废都第16次检查，中下平台、左上平台、右侧平台不对，换一组。",
    }
    c.inbox = { report, report }
    c:advance(300)
    assert(formation(c) == "1,5,3,0")
    c.scene.party_events.clear = true
    c:advance(100)
    assert(c:session("lib.kpq.run").return_reason.phase == "gate")
end

-- 普通队员自己先换位，已有人报错就不复述；漏报只在下一次判错时补充一次。
do
    local c = arrive(103000802, 42, 1028, -135)
    local peer = { character_id = 33, name = "乙", x = 861, y = -75 }
    c.scene.players_complete = true
    c.scene.players = {
        { character_id = 21, name = "甲", x = 678, y = -135 },
        peer,
        { character_id = 71, name = "队长", x = 1186, y = -75 },
    }
    local chats = c:count("party")
    c.scene.party_events.wrong = 1
    c:advance(300)
    assert(formation(c) == "1,4,3,0" and c:count("party") == chats)
    c.inbox = {
        {
            channel = "party",
            sender = "甲",
            text = "废都第1次检查，左侧平台、中下平台、右侧平台不对，换一组。",
        },
    }
    c:advance(300)
    peer.x, peer.y = 950, -195
    c.scene.party_events.wrong = 2
    c:advance(1000)
    assert(formation(c) == "2,4,3,0" and c:count("party") == chats)
    c.scene.party_events.wrong = 3
    assert(
        c:expect("party", chats + 1).text
            == "废都第2次检查，左侧平台、右上平台、右侧平台不对，换一组。"
    )
    c.scene.party_events.wrong = 4
    c:advance(1200)
    assert(c:count("party") == chats + 1)
end

-- 三人局玩家队长占左台；判错后沿用其位置，未满十秒不再多说检查提示。
do
    local c = arrive(103000802, 21, 1028, -135, true)
    local peer = { character_id = 33, name = "队友", x = 861, y = -75 }
    c.scene.players_complete = true
    c.scene.players = { peer, { character_id = 71, name = "队长", x = 678, y = -135 } }
    c:advance(9000)
    c.scene.party_events.wrong = 1
    c:advance(100)
    assert(formation(c) == "3,4,1")
    peer.x, peer.y = 950, -195
    c:advance(9000)
    for _, call in ipairs(c.calls.party or {}) do
        assert(not call.text:find("大家站稳了", 1, true))
    end
    assert(c:expect("party", c:count("party") + 1, 2000).text:find("大家站稳了", 1, true))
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
    kpq.page(c, "欢迎来到第二关")
    peers[1].x, peers[1].y = -719, -264
    peers[2].x, peers[2].y = -584, -255
    c.character.x, c.character.y, c.character.on_rope = -481, 25, true
    c.character.on_ground = false
    assert(c:expect("npc_talk", 3, 2500).npc_id == 9020001, "机器人队长不用等十秒提醒")
end
