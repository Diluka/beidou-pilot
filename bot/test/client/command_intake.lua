-- 只在原生观察、收件与动作边界驱动主控；等待期间任何移动都会被 MockClient 报错。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local function blocked()
    local c = Client.new()
    c:write(
        "config.conf",
        c:read("config.conf") .. "manage_chat=1\nmanage_hunt=0\nstop_distance=20\nfollow_distance=40\n"
    )
    c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "东", x = 95, y = 100 } }
    c.shop = { open = true }
    c:start()
    c:advance(500)
    return c
end

do
    local c = blocked()
    local stop = c:command("stop", { created_ms = 5 })
    local move = c:command("move", { move_kind = "npc", target = "东", created_ms = 6, source = "web" })
    local missing = c:command("move", { move_kind = "npc", target = "西", created_ms = 7 })
    local denied = c:command("hunt", { created_ms = 8 })
    local stale = c:command("move", { move_kind = "npc", target = "东", scene_generation = 2, created_ms = 9 })
    local malformed = c:command("stop", { created_ms = "1e999" })
    c:advance(300)
    assert(c:read("queue/rejected/" .. stop) == "rejected=superseded\n")
    assert(c:read("queue/rejected/" .. missing) == "rejected=target_not_found\n")
    assert(c:read("queue/rejected/" .. denied) == "rejected=hunt_disabled\n")
    assert(c:read("queue/rejected/" .. stale) == "rejected=scene_changed\n")
    assert(c:read("queue/rejected/" .. malformed) == "rejected=invalid_created_ms\n")
    assert(not c:read("queue/done/" .. move) and not c:read("queue/rejected/" .. move))
    -- 宿主按空闲 .cmd 投递，不等待同槽 .processing 回执。
    c:write("queue/slot2.cmd", "id=late\nkind=stop\nsource=host\nttl=0\ncreated_ms=4\n")
    c:advance(300)
    assert(c:read("queue/rejected/late") == "rejected=superseded\n")
    c.shop.open = false
    c:allow("move")
    assert(c:expect("move").keys[1] == "right" and c:read("queue/done/" .. move) == "ok\n")
end

do
    local c = blocked()
    c:allow("whisper")
    local move = c:command("move", { move_kind = "npc", target = "东", created_ms = 1 })
    c.inbox =
        { { id = "chat-follow", sender = "Alice", channel = "whisper", text = "#跟随", bytes = 5, created_ms = 2 } }
    c:advance(500)
    assert(c:read("queue/rejected/" .. move) == "rejected=superseded\n" and c:count("whisper") == 0)
    c.scene.players = { { name = "Alice", character_id = 11, x = 95, y = 100 } }
    c.shop.open = false
    c:allow("move")
    assert(c:expect("move").keys[1] == "right" and c:count("whisper") == 1)
    assert(c:read("events.jsonl"):find('"request_id":"chat-follow"', 1, true))
end

do
    local c = blocked()
    local map = c.world.map_id
    c.shop.open, c.world.map_id = false, nil
    local stop = c:command("stop", { created_ms = 1 })
    local invalid = c:command("move", { move_kind = "npc", target = "不存在", created_ms = 2 })
    c:advance(300)
    assert(c:read("queue/done/" .. stop) == "ok\n")
    assert(c:read("queue/rejected/" .. invalid) == "rejected=world_unavailable\n")
    -- ready=false 时原生暂停 Lua 回调，文件保留到恢复后的第一拍再裁决。
    c.world.ready = false
    local move = c:command("move", { move_kind = "npc", target = "东", map_id = map, scene_generation = 1 })
    c:advance(300)
    assert(not c:read("queue/done/" .. move) and not c:read("queue/rejected/" .. move))
    c.world.ready = true
    c:enter(map, 10, 100)
    c:advance(300)
    assert(c:read("queue/rejected/" .. move) == "rejected=scene_changed\n")
end

-- 受理时读取的是前驱，投递时新主控已经运行多拍。只允许有效期内、同角色的直接前驱。
do
    local c = Client.new()
    c:write("config.conf", "manage_advance=0\nmanage_ap=0\nmanage_sp=0\nmanage_rewards=1\nmanage_refuge=0\n")
    c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "东", x = 95, y = 100 } }
    local previous = c:start()
    c:wait(function() return c:read("reward.request") == previous .. "\n" end, 3000)
    c:start({ handoff_from = previous, reward_resume = { session = previous, status = "claimed" } })
    c:advance(500)
    local function send(session, actor, age)
        return c:command("move", {
            move_kind = "npc",
            target = "东",
            session_id = session,
            character_id = actor,
            created_ms = (os.time() - age) * 1000,
            ttl = 300,
            map_id = c.world.map_id,
            scene_generation = c.world.scene_generation,
        })
    end
    local move = send(previous, 42, 1)
    local wrong = send(previous, 43, 0)
    local stale = send("unrelated", 42, 0)
    local expired = send(previous, 42, 300)
    c:allow("move")
    assert(c:expect("move").keys[1] == "right" and c:read("queue/done/" .. move) == "ok\n")
    assert(c:read("queue/rejected/" .. wrong) == "rejected=character_changed\n")
    assert(c:read("queue/rejected/" .. stale) == "rejected=session_changed\n")
    assert(c:read("queue/rejected/" .. expired) == "rejected=expired\n")
end
