local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")

-- 第三关实测：队长在 (1186,-75) 已打开克鲁特领题页，下一步按下前原生明确拒绝。
local function open_page()
    local c = kpq.leader()
    for _, map in ipairs({ 103000801, 103000802 }) do
        c:advance(200)
        c.scene.party_events.clear = true
        c:advance(200)
        assert(c:session("lib.kpq.run").return_reason.clear)
        c.scene.party_events.clear = false
        c:enter(map, 1186, -75)
    end
    local pose = c.character.physics
    pose.x, pose.y, pose.on_ground = 1186, -75, true
    for i = 1, 3 do
        pose.update_id = i
        c:advance(60)
    end
    local talk = c:expect("npc_talk", 2)
    assert(talk.npc_id == 9020001)
    c:dispatch(talk)
    local closed = c.dialog
    c.dialog = {
        dialog_open = true,
        dialog_address = "0xAA",
        npc_id = 9020001,
        lines = { "嗨。欢迎来到第三阶段。", "在我旁边，你会看到一些平台。" },
        buttons = { { control_id = 8193, game_x = 827, game_y = 406, width = 46, height = 18 } },
    }
    return c, talk, closed
end

local function draw()
    local c, talk, closed = open_page()
    local reply = c:expect("npc_reply")
    assert(reply.action == "next" and reply.session_id == talk.session_id)
    return c, reply, closed
end

-- 正文已经读过，按下前暂缺一帧。恢复后仍要重新等按钮稳定，不能沿用缺读前的计时。
for _, change in ipairs({ "same", "npc", "window", "timeout" }) do
    local c, talk = open_page()
    c:advance(300)
    local lines = c.dialog.lines
    c.dialog.lines = {}
    if change == "npc" then c.dialog.npc_id = 9020002 end
    if change == "window" then c.dialog.dialog_address = "0xBB" end
    c:advance(20)
    assert(c:count("npc_reply") == 0)
    if change == "timeout" then
        for _ = 1, 18 do
            c:tick(500)
        end
        c:expect_failure(talk.session_id, "npc_button_unstable")
    elseif change ~= "same" then
        c:expect_failure(talk.session_id, "dialog_changed")
    else
        c.dialog.lines = lines
        c:advance(200)
        assert(c:count("npc_reply") == 0 and c:session(talk.session_id).status == "running")
        c:dispatch(c:expect("npc_reply"))
        c:advance(500)
        assert(c:count("npc_reply") == 1 and c:count("npc_talk") == 2)
    end
end

do
    local c, reply, closed = draw()
    c:reject(reply, "npc_target_changed")
    c:advance(100)
    -- 同一页重新排版，必须重新取得稳定按钮，不重新找 NPC 对话。
    c.dialog.lines = { "嗨。欢迎来到第三阶段。在我旁边，", "你会看到一些平台。" }
    c.dialog.buttons[1].game_y = 414
    c:advance(220)
    assert(c:count("npc_reply") == 1)
    local next_reply = c:expect("npc_reply", 2)
    assert(next_reply.action == "next" and next_reply.session_id == reply.session_id)
    c:dispatch(next_reply)
    c:advance(700)
    assert(c:count("npc_reply") == 2)
    c.dialog = closed
    c:advance(500)
    assert(c:count("npc_talk") == 2 and c:session(reply.session_id).status == "running")
end

for _, failure in ipairs({ "window", "body", "dispatched", "unknown" }) do
    local c, reply, closed = draw()
    if failure == "unknown" then
        c:feedback(reply, { effect = "unknown", reason = "npc_target_changed" })
        c:advance(1700)
        assert(c:session(reply.session_id).status == "running")
    elseif failure == "dispatched" then
        c:dispatch(reply)
        c:advance(1500)
        c.dialog = closed
    else
        c:reject(reply, "npc_target_changed")
        if failure == "window" then
            c.dialog.dialog_address = "0xBB"
        else
            c.dialog.lines = { "传送门已经打开" }
        end
        c:advance(500)
        c:expect_failure(reply.session_id, "dialog_changed")
    end
    c:advance(500)
    assert(c:count("npc_talk") == 2 and c:count("npc_reply") == 1)
end
