local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")
local c = kpq.leader()
assert(c:expect("party", 2, 4000).text:find("自动带队", 1, true))

-- 缺权限不执行；未接管时在场内开齐权限，不需要出图再进一次。
for _, key in ipairs({ "party", "coordination", "chat", "quest", "rewards", "travel", "hunt" }) do
    local bot = kpq.city()
    local enabled = bot:read("management.state")
    bot:write("management.state", enabled:gsub("manage_" .. key .. "=1\n", ""))
    bot:enter(103000800, 545, 111)
    bot:advance(600)
    assert(not bot:read("kpq.session") and bot:count("npc_talk") == 0 and bot:session(bot.id).status == "running", key)
    bot:write("management.state", enabled)
    assert(bot:expect("npc_talk").npc_id == 9020001, key)
    bot:write("management.state", enabled:gsub("manage_" .. key .. "=1\n", ""))
    bot:advance(500)
    bot:write("management.state", enabled)
    bot:advance(500)
    assert(not bot:session("lib.kpq.run") and bot:count("npc_talk") == 1, key)
end

-- 未通过点名时不能领题。前一位队员离开后，连续两秒的完整观察才可以过门。
do
    local bot = kpq.enter()
    bot.scene.players_complete = false
    bot:advance(800)
    assert(bot:count("npc_talk") == 0)
    bot.scene.players_complete = true
    bot.scene.party_events.clear = true
    assert(bot:expect("move").keys[1] == "right")
    bot.character.x, bot.character.y = 716, 115
    assert(#bot:expect("move", 2).keys == 0)
    bot:advance(2200)
    table.remove(bot.scene.players, 1)
    bot:advance(1500)
    bot.scene.players_complete = false
    bot:advance(600)
    bot.scene.players_complete = true
    bot:advance(1900)
    assert(bot:count("move") == 2)
    assert(bot:expect("move", 3, 300).keys[1] == "up")
    bot:advance(600)
    assert(bot:count("move") == 4 and #bot.held == 0)
    bot:enter(103000801, 100, 100)
    bot:advance(200)
    assert(bot:session("lib.kpq.run"))
end

-- 玩家带队，确认本人不替队长报名。领题后即使只变队长、代次不变也不能沿用旧授权。
do
    local bot = kpq.city()
    local id = bot:command("kpq")
    bot:advance(300)
    assert(bot:read("queue/rejected/" .. id) == "rejected=kpq_leader_required\n")
    bot:enter(103000800, 545, 111)
    local active = bot:expect("npc_talk").session_id
    bot.character.party.leader_id = 33
    bot:advance(600)
    bot:expect_failure(active, "kpq_identity_changed")
    assert(bot:session(active).control_released and not bot:session("lib.kpq.run"))
    assert(bot:read("kpq.session") == "" and bot:count("npc_talk") == 1)
end

-- 副本内即使执行者停手也不得离场；晚到的非法命令不能抢占停止。
do
    local bot = kpq.enter()
    local id = bot:expect("npc_talk").session_id
    bot:allow("whisper")
    bot.chat = { channel = 2 }
    bot.inbox = { { channel = "party", sender = "队长", text = "#频道 3" } }
    assert(bot:expect("whisper").text:find("不能离开副本", 1, true))
    local stop = bot:command("stop")
    local supply = bot:command("supply")
    local away = bot:command("move", { move_kind = "map", target = "260000000" })
    bot:advance(500)
    assert(bot:read("queue/done/" .. stop) == "ok\n")
    assert(bot:session(id).status == "cancelled" and bot:session(id).control_released)
    for _, request in ipairs({ supply, away }) do
        assert(bot:read("queue/rejected/" .. request) == "rejected=kpq_exit_forbidden\n")
    end
    for map = 103000800, 103000805 do
        bot:enter(map, 100, 100)
        local follow = bot:command("follow", { target = "场外" })
        bot:advance(500)
        assert(bot:read("queue/rejected/" .. follow) == "rejected=kpq_exit_forbidden\n")
    end
    assert(not bot:session("lib.kpq.run") and bot:count("npc_talk") == 1)
end
