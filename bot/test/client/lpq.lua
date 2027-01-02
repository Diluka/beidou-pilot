local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local seven, eight, nine = 922010700, 922010800, 922010900
local points = {
    { -217, -223, 187 },
    { -150, -223, 194 },
    { -217, -184, 188 },
    { -150, -184, 195 },
    { -82, -184, 204 },
    { -215, -145, 189 },
    { -149, -145, 196 },
    { -84, -145, 205 },
    { -13, -145, 215 },
}
local npc = { 159, -204, 257 }

local function place(c, point)
    local a, pose = c.character, c.character.physics
    a.x, a.y, a.on_ground, a.on_rope = point[1], point[2], true, false
    pose.x, pose.y, pose.on_ground = a.x, a.y, true
    pose.support_foothold_id, pose.update_id = point[3], (pose.update_id or 0) + 1
    c:advance(100)
    pose.update_id = pose.update_id + 1
    c:advance(100)
end

local function start(id, size, origin, authorization, incomplete, wrong)
    local c = Client.new()
    c:allow("move", "jump", "npc_talk", "npc_reply", "party")
    c.character.id, c.character.level, c.world.map_id = id, 40, origin or seven
    local members = {}
    for i = 11, 10 + size do
        members[#members + 1] = i
        if i ~= id then
            local point = i == 16 and npc or points[i == 15 and 9 or i - 10]
            table.insert(c.scene.players, { character_id = i, name = "玩家" .. i, x = point[1], y = point[2] })
        end
    end
    c.character.party = { status = "joined", id = 19, generation = 2, leader_id = 10 + size, member_ids = members }
    c.scene.party_events = { clear = false, wrong = wrong or 0, pickups = {} }
    c.shop = { open = false }
    c:start(true)
    c:manage("party", "coordination", "chat", "travel", authorization or "lpq")
    c.scene.players_complete = not incomplete
    if origin ~= eight then
        c:advance(400)
        c:enter(eight, -190, 454)
    end
    place(c, { -190, 454, 191 })
    c:advance(300)
    return c
end

-- 只开废都或无完整五人队，都不能仅凭地图接手。
for _, args in ipairs({ { 11, 5, seven, "quest" }, { 11, 4 } }) do
    local c = start(table.unpack(args))
    assert(not c:session("lib.lpq.run") and #c.held == 0 and c:count("npc_talk") == 0)
end

for _, mode in ipairs({ "stop", "disable", "roster", "scene" }) do
    local c = start(11, 5)
    local id = assert(c:session("lib.lpq.run")).id
    assert(c.held[1] == "right")
    if mode == "stop" then
        c:command("stop")
    elseif mode == "disable" then
        c:manage("party", "coordination", "chat", "travel")
    elseif mode == "roster" then
        c.character.party.generation = 3
    else
        c:enter(nine, 100, 100)
    end
    c:advance(600)
    local ended = c:session(id)
    if mode == "roster" then c:expect_failure(id, "lpq_identity_changed") end
    if mode == "scene" then c:expect_failure(id, "unexpected_map") end
    assert(not c:session("lib.lpq.run") and ended.control_released and #c.held == 0)
    assert(ended.return_reason ~= "lpq_passed" and c:count("npc_talk") == 0)
end

-- 执行者已准备好带队通知，但主控尚未转发时，换队长必须撤下消息，即使队伍代次不变。
do
    local c = start(15, 5, seven, "lpq", true)
    local id = c:session("lib.lpq.run").id
    c.scene.players_complete = true
    c:wait(function() return c:session(id).return_reason.say end)
    assert(c:count("party") == 0)
    c.character.party.leader_id = 11
    c:advance(1000)
    local ended = c:session(id)
    if ended.status == "failed" then c:expect_failure(id, "lpq_identity_changed") end
    assert(ended.control_released and c:count("party") == 0)
end

-- 真人队长自选五号箱。队员按真实站位换组；过期通报与旁观者发言均不能改组。
do
    local c = start(13, 5, eight)
    local leader = c.scene.players[4]
    leader.x, leader.y = -82, -184
    place(c, points[3])
    c:advance(1400)
    local function spot() return c:session("lib.lpq.run").return_reason.spot end
    assert(spot() == 3 and c:count("npc_talk") == 0)
    local closed = c.dialog
    c.dialog = { dialog_open = true, dialog_address = "0x110", npc_id = 2040047 }
    c:advance(1500)
    assert(not c:session("lib.lpq.run").return_reason.blocked_dialog and spot() == 3)
    c.dialog = closed
    local report = "时空裂缝第1次检查，2号箱、4号箱、5号箱、1号箱、3号箱不对，换一组。"
    c.inbox = {
        { channel = "party", sender = "玩家11", text = report, party_generation = 1 },
        { channel = "party", sender = "外人", text = report, party_generation = 2 },
    }
    c:advance(300)
    assert(spot() == 3)
    c.inbox = { { channel = "party", sender = "玩家11", text = report, party_generation = 2 } }
    c:advance(300)
    assert(spot() == 6 and c:count("npc_talk") == 0)
end

local function reply(c, talk, text)
    assert(talk.npc_id == 2040043)
    c:dispatch(talk)
    local closed = c.dialog
    c.dialog = {
        dialog_open = true,
        dialog_address = "0xAA",
        npc_id = 2040043,
        focused_talk_dialog_open = true,
        focused_window = { address = "0xAA", type_name = "CUITalk" },
        lines = { text },
        buttons = { { control_id = 1, game_x = 455, game_y = 333, width = 44, height = 17 } },
    }
    local click = c:expect("npc_reply", c:count("npc_reply") + 1)
    assert(click.npc_id == 2040043 and click.action == "next")
    c:dispatch(click)
    c.dialog = closed
    c:advance(300)
end

-- 缺少判题观察时继续等待。领题确实被挡才结束外部对话，关窗期间撤权也应停手。
for _, revoke in ipairs({ false, true }) do
    local c = start(15, 5)
    local worker, closed = c:session("lib.lpq.run").id, c.dialog
    c.dialog = {
        dialog_open = true,
        dialog_address = "0xBB",
        npc_id = 2040047,
        focused_talk_dialog_open = true,
        focused_window = { address = "0xBB", type_name = "CUITalk" },
        buttons = { { control_id = 2, game_x = 385, game_y = 437, width = 85, height = 19 } },
    }
    local events = c.scene.party_events
    c.scene.party_events = nil
    c:advance(1500)
    assert(not c:read("events.jsonl"):find("agent/dialog_recovery"))
    c.scene.party_events = events
    local close = c:expect("npc_reply")
    assert(close.action == "close" and close.session_id == c.id)
    c:dispatch(close)
    if revoke then
        c:manage("party", "coordination", "chat", "travel")
        c:advance(12000)
        assert(c:session(c.id).status == "running" and c:session(worker).control_released)
        assert(c:read("state.json"):find('"reason":"lpq_disabled"'))
    else
        c.dialog = closed
        c:advance(400)
        place(c, npc)
        local talk = c:expect("npc_talk")
        assert(talk.session_id == worker)
        reply(c, talk, "欢迎来到玩具塔，请站在箱子上。")
    end
end

-- 已有判错说明题目已领，历史次数不能排除当前站位。新检查派发后主控重启也不重复检查。
do
    local c = start(15, 5, eight, "lpq", false, 2)
    place(c, npc)
    c:advance(800)
    assert(c:count("npc_talk") == 0 and c:session("lib.lpq.run").return_reason.spot == 9)
    place(c, points[9])
    local check = c:expect("npc_talk")
    c:dispatch(check)
    c:cancel()
    c:advance(500)
    assert(c:session(check.session_id).control_released)
    c:start(true)
    c:advance(2000)
    assert(not c:session("lib.lpq.run") and c:count("npc_talk") == 1 and #c.held == 0)
end

local function lead(size)
    local c = start(10 + size, size, eight)
    place(c, npc)
    reply(
        c,
        c:expect("npc_talk"),
        "嗨。欢迎来到 玩具塔副本阶段8。在这个阶段，让5名成员站在那些箱子上。"
    )
    return c
end

-- 五人局机器人队长亲自占九号箱；人数不对只有提示。有效检查只给特效，不等不存在的页。
do
    local c = lead(5)
    place(c, points[9])
    assert(c:session("lib.lpq.run").return_reason.spot == 9)
    reply(c, c:expect("npc_talk", 2), "看起来你还没有找到5个箱子。请考虑不同的箱子组合。")
    local check = c:expect("npc_talk", 3)
    assert(c:session("lib.lpq.run").return_reason.wrong == 0)
    c:dispatch(check)
    c.scene.party_events.wrong = 1
    c:advance(1200)
    assert(c:count("npc_reply") == 2 and c:count("npc_talk") == 3)
    assert(
        c:expect("party", 2).text
            == "时空裂缝第1次检查，1号箱、2号箱、3号箱、4号箱、9号箱不对，换一组。"
    )
    c.scene.players[3].x = -82
    c:dispatch(c:expect("npc_talk", 4))
    c.scene.party_events.clear = true
    c:advance(600)
    assert(c:session("lib.lpq.run").return_reason.phase == "gate" and #c.held == 0)
    assert(c:count("npc_reply") == 2)
    c.scene.players = {}
    c:advance(2200)
    assert(c.held[1] == "right")
    local next_jump = c:count("jump") + 1
    place(c, { 49, -138, 217 })
    c:wait(function() return c.held[1] == "up" end)
    c:expect("jump", next_jump)
    c.character.on_ground, c.character.on_rope = false, true
    c:advance(300)
    place(c, { -120, -391, 197 })
    c:wait(function() return c.held[1] == "up" end)
    local session = c:session("lib.lpq.run")
    c:enter(nine, 100, 100)
    c:advance(400)
    local ended = c:session(session.id)
    assert(ended.return_reason == "lpq_passed" and ended.control_released and #c.held == 0)
end

-- 六人局队长留在箱外。未确认结果时不能重复交谈或假定通过。
do
    local c = lead(6)
    local check = c:expect("npc_talk", 2)
    assert(c:session("lib.lpq.run").return_reason.spot == 0)
    c:dispatch(check)
    c:advance(9000)
    c:expect_failure(check.session_id, "npc_page_missing")
    assert(c:count("npc_talk") == 2 and c:count("npc_reply") == 1 and #c.held == 0)
end
