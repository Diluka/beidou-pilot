-- Web 作业只能停止原来的请求。目标已换、已完成或同拍收到新命令时，迟到的停止必须被拒绝。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local a, b, d = ("a"):rep(32), ("b"):rep(32), ("d"):rep(32)

local function stop(c, target, session, actor)
    return c:command("stop", {
        if_request_id = target,
        session_id = session or c.id,
        character_id = actor or c.character.id,
        created_ms = 10,
    })
end

local function rejected(c, id)
    local reply = c:wait(function() return c:read("queue/rejected/" .. id) end)
    assert(reply == "rejected=target_changed\n", reply)
end

local function cancel(c, id)
    local request = stop(c, id)
    c:wait(function() return c:read("queue/done/" .. request) == "ok\n" end)
    c:advance(500)
    assert(#c.held == 0 and c:session("lib.movement.executor").control_released)
    assert(c:session("lib.combat.executor").control_released)
end

-- 过场暂停主控，移动与定向取消会在恢复首拍一起认领。未授权任何动作，误派发即失败。
for _, replace in ipairs({ false, true }) do
    local c = Client.new()
    c.scene.npcs = { { object_id = 11, template_id = 9020000, name = "东", x = 95, y = 100 } }
    c:start()
    c:advance(500)
    c.world.ready = false
    c:advance(200)
    c:command("move", { id = a, move_kind = "npc", target = "东", created_ms = 2 })
    local request = stop(c, a)
    if replace then c:command("move", { id = b, move_kind = "npc", target = "东", created_ms = 11 }) end
    c:advance(300)
    assert(not c:read("queue/done/" .. request) and not c:read("queue/rejected/" .. request))
    c.world.ready = true
    if replace then
        c:allow("move")
        rejected(c, request)
        assert(c:read("queue/rejected/" .. a) == "rejected=superseded\n")
        assert(c:read("queue/done/" .. b) == "ok\n" and c:expect("move").keys[1] == "right")
    else
        c:advance(1000)
        assert(c:read("queue/done/" .. request) == "ok\n")
        assert(c:read("queue/rejected/" .. a) == "rejected=cancelled\n")
        assert(not c:read("queue/done/" .. a) and c:count("move") == 0)
    end
end

-- 此前的移动已实际派发；同拍撤销新目标不能恢复原路线。
do
    local c = Client.new()
    c.scene.npcs = { { object_id = 11, template_id = 9020000, name = "东", x = 95, y = 100 } }
    c:start()
    c:allow("move")
    c:command("move", { id = d, move_kind = "npc", target = "东", created_ms = 1 })
    assert(c:expect("move").keys[1] == "right")
    c.world.ready = false
    c:advance(300)
    local before = c:count("move")
    c:command("move", { id = a, move_kind = "npc", target = "东", created_ms = 2 })
    local request = stop(c, a)
    c.world.ready = true
    c:advance(1000)
    assert(c:read("queue/done/" .. request) == "ok\n" and c:read("queue/rejected/" .. a) == "rejected=cancelled\n")
    assert(c:read("queue/move-results/" .. d) == "rejected=superseded\n")
    assert(c:count("move") == before and #c.held == 0)
end

-- 窗口期间尚未执行的命令也有原作业号。只允许定向撤销同一条，不能盖过新指令。
do
    local c = Client.new()
    c.shop = { open = true }
    c.scene.npcs = { { object_id = 11, template_id = 9020000, name = "东", x = 95, y = 100 } }
    c:start()
    c:advance(500)
    c:command("move", { id = a, move_kind = "npc", target = "东" })
    c:advance(300)
    rejected(c, stop(c, b))
    local first = stop(c, a)
    c:command("move", { id = b, move_kind = "npc", target = "东" })
    rejected(c, first)
    assert(c:read("queue/rejected/" .. a) == "rejected=superseded\n")
    local cancel_b = stop(c, b)
    c:advance(300)
    assert(c:read("queue/done/" .. cancel_b) == "ok\n" and c:read("queue/rejected/" .. b) == "rejected=cancelled\n")
    c.shop.open = false
    c:advance(1000)
    assert(not c:read("queue/done/" .. b) and #c.held == 0)
end

do
    local c = Client.new()
    c:allow("move")
    c.scene.npcs = { { object_id = 11, template_id = 9020000, name = "东", x = 95, y = 100 } }
    c:start()
    c:advance(500)
    local function move(id) c:command("move", { id = id, move_kind = "npc", target = "东", created_ms = 2 }) end
    move(a)
    assert(c:expect("move").keys[1] == "right")
    rejected(c, stop(c, b))
    rejected(c, stop(c, a, "other"))
    rejected(c, stop(c, a, c.id, 8))
    assert(c.held[1] == "right" and not c:read("queue/move-results/" .. a))

    -- 两种写入顺序；旧作业停止的时间戳更新，也不能覆盖同拍的新目标。
    local first = stop(c, a)
    move(b)
    rejected(c, first)
    assert(c:read("queue/done/" .. b) == "ok\n")
    move(d)
    rejected(c, stop(c, b))
    assert(c:read("queue/done/" .. d) == "ok\n")
    cancel(c, d)
    assert(c:read("queue/move-results/" .. d) == "rejected=cancelled\n")

    local done = ("e"):rep(32)
    move(done)
    c:wait(function() return c.held[1] == "right" end)
    c.character.x = 94
    c:wait(function() return c:read("queue/move-results/" .. done) == "ok\n" end)
    rejected(c, stop(c, done))
    assert(c:read("queue/move-results/" .. done) == "ok\n")
end

for _, kind in ipairs({ "hunt", "combat" }) do
    local c = Client.new()
    c:manage("hunt")
    c:allow("skill")
    c.world.facing = "Right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c.scene.monsters = {
        {
            object_id = 7,
            template_id = 100100,
            x = 60,
            y = 100,
            active = true,
            attack_rect = { left = 44, right = 76, top = 60, bottom = 100 },
        },
    }
    c:start()
    c:advance(500)
    c:command(kind, kind == "hunt" and { id = a } or { id = a, mode = "objects", object_ids = "7" })
    local shot = c:expect("skill")
    cancel(c, a)
    assert(c:expect("release").token == shot.token and c:count("skill") == 1)
    rejected(c, stop(c, a))
end

-- 跨图作业以外部号取消，不能把内部导航编号当作授权。
do
    local c = Client.new()
    c:manage("travel")
    c:allow("move")
    c.terrain.portals = { { index = 3, name = "east", x = 60, y = 110, target_map_id = 101000000, type = 2 } }
    c:start(true)
    c:advance(500)
    c:command("move", { id = a, move_kind = "map", target = 101000000 })
    local header = c:wait(function() return c:read("agent-routes.request") end)
    c:write("agent-routes.result", header .. "G\t101000000\nL\t103000000\t101000000\teast\t60,110\t\nend\n")
    assert(c:expect("move").keys[1] == "right")
    rejected(c, stop(c, b))
    cancel(c, a)
    assert(c:read("queue/move-results/" .. a) == "rejected=cancelled\n")
end
