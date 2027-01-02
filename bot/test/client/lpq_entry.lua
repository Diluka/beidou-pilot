local f = dofile(BOT_ROOT .. "/test/lpq_fixture.lua")

-- 首关现场启动，或由玩家手动进场。队长、队员都只报到，不发大厅准备或报名。
for _, id in ipairs({ 15, 11 }) do
    local c = f.start(id, 922010100, -120, -180, -2996)
    assert(c:expect("party").text == "时空裂缝首关报到，我是物理攻击。")
    local worker = assert(c:session("lib.lpq.run")).id
    local signup = c:command("lpq")
    c:advance(500)
    assert(c:read("queue/rejected/" .. signup) == "rejected=lpq_leader_required\n")
    assert(c:session(worker).status == "running" and c:count("npc_talk") == 0)
    f.say(c, 12, "时空裂缝首关报到，我是瞬移法师。")
    f.say(c, 13, "时空裂缝首关报到，我是隐身飞侠。")
    f.say(c, 14, "时空裂缝首关报到，我是远程弓手。")
    if id == 15 then
        f.say(c, 11, "时空裂缝首关报到，我是物理攻击。")
        c.scene.monsters = { { object_id = 1, template_id = 9300006, active = true, x = -90, y = -180 } }
        assert(c:expect("skill").session_id == worker)
    else
        -- 真人队长不报到，队员按余下四人的名册执行。
        c.scene.drops = { { object_id = 2, item_id = 4001022, landed = true, x = -120, y = -2996 } }
        f.stand(c, -120, -2996)
        assert(c:expect("pickup", 1, 11000).session_id == worker)
    end
end

do
    local c = f.lobby(15)
    f.enter(c, 922010100, -120, -180)
    assert(c:expect("party").text == "时空裂缝首关报到，我是物理攻击。")
    assert(c:count("npc_talk") == 0)
end

-- 正在大厅等确认时手动入场：不继续等大厅回复，重新核对本关分工。
do
    local c = f.lobby(15)
    c:command("lpq")
    assert(c:expect("party").text == "时空裂缝准备报名，请队员确认等级和分工。")
    f.enter(c, 922010100, -120, -180)
    f.sent(c, "时空裂缝首关报到，我是物理攻击。")
    assert(c:count("npc_talk") == 0)
end

-- 中途接手要收本关的分工，不能把首关消息当作本关的远程人选。
for _, level in ipairs({ 2, 3, 4, 5, 7, 9 }) do
    local c = f.start(15, 922010000 + 100 * level, 213, -855)
    local prefix = ("时空裂缝第%d关报到，我是"):format(level)
    assert(c:expect("party").text == prefix .. "物理攻击。")
    local worker = assert(c:session("lib.lpq.run")).id
    f.say(c, 11, prefix .. "物理攻击。")
    f.say(c, 12, prefix .. "瞬移法师。")
    f.say(c, 13, prefix .. "隐身飞侠。")
    f.say(c, 14, "时空裂缝首关报到，我是远程弓手。")
    c:advance(600)
    assert(c:session(worker).return_reason.phase == "formation" and #c.held == 0)
    if level == 5 then
        f.say(c, 14, prefix .. "远程弓手。")
        f.stand(c, 213, -855)
        c:wait(function() return c.held[1] == "up" end)
    end
end

-- 早已分过工的队员仍能回应晚到队友的本关补报，只认当前关卡。
do
    local c = f.first(11)
    c.scene.party_events.clear = true
    f.stand(c, -38, -180)
    f.enter(c, 922010200, 168, -2123)
    c:advance(500)
    local sent = c:count("party")
    f.say(c, 12, "时空裂缝首关，请补报分工。")
    c:advance(1000)
    assert(c:count("party") == sent)
    f.say(c, 12, "时空裂缝第2关，请补报分工。")
    f.sent(c, "时空裂缝第2关报到，我是物理攻击。")
    assert(c:session(c.worker).return_reason.phase ~= "formation")
end

-- 数字门按当前排继续，不从第一排重走，也不用先报职业。
do
    local c = f.start(11, 922010600, 61, -913)
    f.stand(c, 61, -913)
    c:wait(function() return c.held[1] == "up" end)
    assert(c:session("lib.lpq.run").return_reason.phase == "numbers_3" and c:count("party") == 0)
end

-- 第八关已经开门，整局权限可继续第九关，重新确认射手；只需射手，不再要求过往专房职业。
do
    local c = f.start(11, 922010800, -190, 454)
    c.scene.party_events.clear = true
    f.stand(c, -120, -391, 197)
    local worker = assert(c:session("lib.lpq.run")).id
    f.enter(c, 922010900, 680, 184)
    f.sent(c, "时空裂缝第9关报到，我是物理攻击。")
    for _, id in ipairs({ 12, 13, 15 }) do
        f.say(c, id, "时空裂缝第9关报到，我是物理攻击。")
    end
    f.say(c, 14, "时空裂缝第9关报到，我是远程弓手。")
    c.scene.monsters = { { template_id = 9300012, object_id = 31, x = 710, y = 184, active = true } }
    assert(c:expect("skill").session_id == worker and c:count("npc_talk") == 0)
end

-- 冷启动时已开门、本人零票。队长无需重做报到和提交，仍须等队员先走。
do
    local c = f.lobby(15)
    f.enter(c, 922010300, -187, -1563)
    c.scene.party_events.clear = true
    f.stand(c, -187, -1563)
    c:advance(600)
    assert(c:session("lib.lpq.run").return_reason.phase == "gate" and #c.held == 0)
    c.scene.players = {}
    c:advance(2200)
    f.stand(c, -187, -1563)
    c:wait(function() return c.held[1] == "up" end)
    assert(c:count("party") == 0 and c:count("npc_talk") == 0)
end

-- 留在分房、领奖或退场图时，没有本局任务记录不推测房间进度或领奖结果。
for _, map in ipairs({ 922010201, 922010405, 922010501, 922011000, 922011100, 922010000 }) do
    local c = f.start(11, map, 190, -1133)
    assert(not c:session("lib.lpq.run") and c:count("npc_talk") == 0 and c:count("party") == 0)
end

-- 主控补位前不曾接手这局，按当前授权和名册行动。
do
    local c = f.lobby(15)
    c:cancel()
    c:advance(500)
    c.world.map_id = 922010100
    c:start({ agent_maintenance = true, handoff_idle = "resident", handoff_from = c.id })
    f.sent(c, "时空裂缝首关报到，我是物理攻击。")
end

-- 队伍信息晚到时看当下身份；等待期间收到停止、替换，则不得再接手。
for _, command in ipairs({ "resume", "stop", "follow" }) do
    local c = f.lobby(11)
    local party = c.character.party
    c.character.party = { status = "unknown" }
    c:enter(922010100, -120, -180)
    c:advance(600)
    assert(not c:session("lib.lpq.run"))
    if command ~= "resume" then
        local id = c:command(command, command == "follow" and { target = "玩家15" } or nil)
        c:advance(500)
        assert(c:read("queue/done/" .. id) == "ok\n")
    end
    c.character.party = party
    c:advance(800)
    if command == "resume" then
        f.sent(c, "时空裂缝首关报到，我是物理攻击。")
    else
        assert(not c:session("lib.lpq.run") and c:count("party") == 0, command)
    end
end
