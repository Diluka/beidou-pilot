local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

-- 追赶中折返不等同于重新起步。停在 40 内后，距离超过 80 才再次追赶。
do
    local c = Client.new()
    c:manage("party")
    local other = { character_id = 7, name = "Alice", x = 95, y = 100 }
    c.scene.players = { other }
    c:allow("move")
    c:start()
    c:advance(500)
    c:command("follow", { target = other.name })
    assert(c:expect("move").keys[1] == "right")
    c.character.x, other.x = 63, 1
    c:advance(120)
    assert(c.held[1] == "left")
    c.character.x = 41
    c:advance(120)
    assert(#c.held == 0)
    c.character.x = 81
    c:advance(6000)
    assert(#c.held == 0)
    c.character.x = 82
    c:advance(120)
    assert(c.held[1] == "left")
    local _, accepts = c:read("events.jsonl"):gsub("agent/movement/accept", "")
    assert(accepts == 1, "续订不应重新申请移动槽")
    for _, missing in ipairs({
        {},
        { { name = "Bob", character_id = 7, x = 1, y = 100 } },
        { { name = "Alice", character_id = 7, y = 100 } },
        { { name = "Alice", character_id = 7, x = 1, y = 35 } },
    }) do
        c.scene.players = missing
        c:advance(200)
        assert(#c.held == 0, "目标不明不能继续追旧坐标")
        c.scene.players = { other }
        c:advance(200)
        assert(c.held[1] == "left")
    end
    c:tick(4000)
    assert(#c.held == 0)
    c:advance(200)
    assert(c.held[1] == "left")
    -- 无回调的间隔不是连续缺席；复帧仍未看见时也不能沿用旧坐标。
    c.scene.players = {}
    c:advance(200)
    c:tick(1200)
    assert(#c.held == 0)
    c.scene.players = { other }
    c:advance(200)
    assert(c.held[1] == "left", "同一个人重新可见后应恢复跟随")
    other.character_id = 8
    c:advance(500)
    assert(#c.held == 0 and c:read("events.jsonl"):find('"reason":"target_changed"'))
    c:command("follow", { target = other.name })
    c:advance(200)
    assert(c.held[1] == "left")
    c.scene.players = {}
    c:advance(1200)
    assert(#c.held == 0 and c:read("events.jsonl"):find('"reason":"travel_disabled"'))
    -- 持续低频但每次都能读全名单，也要能结束仅同图的跟随。
    c:command("follow", { target = other.name })
    c:advance(200)
    for _ = 1, 3 do
        c:tick(1200)
    end
    local _, stops = c:read("events.jsonl"):gsub('"reason":"travel_disabled"', "")
    assert(stops == 2)
end

do
    local c = Client.new()
    c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "目标", x = 5000, y = 5000 } }
    c:start()
    c:advance(500)
    local id = c:command("move", { move_kind = "npc", target = "目标" })
    local result = c:wait(function() return c:read("queue/move-results/" .. id) end)
    assert(result == "rejected=target_platform_unknown\n")
end

for _, ending in ipairs({ "arrived", "no_progress", "map_changed" }) do
    local c = Client.new()
    c:manage("hunt")
    c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 95, y = 100 } }
    c:allow("move")
    c:start()
    c:advance(500)
    local id = c:command("move", { move_kind = "npc", target = "拉克里斯", avoid_damage = 1 })
    assert(c:expect("move").keys[1] == "right")
    if ending == "arrived" then
        -- 读取配置时线程停顿，不能丢掉本拍的结算，也不能重建主控或重发移动。
        mock_native.delay_read("/work/bot/management.state")
        c.character.x = 95
        c:tick(100) -- 主控和执行体都到期，先由主控读取。
    elseif ending == "map_changed" then
        c:enter(101000000, 10, 100)
    end
    local result = c:wait(function() return c:read("queue/move-results/" .. id) end, 15000)
    assert(result == (ending == "arrived" and "ok\n" or "rejected=" .. ending .. "\n"))
    if ending == "arrived" then
        local s = c:session(c.id)
        assert(s.status == "running" and s.max_resume_us >= 300000 and s.tick.overruns == 0)
        assert(c:count("move") == 2 and #c:expect("move", 2).keys == 0)
    end
    assert(#c.held == 0 and c:session("lib.movement.executor").control_released)
end
