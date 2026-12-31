local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local function move(c, x, y)
    c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "目标", x = x, y = y } }
    c.character.movement = { max_speed = 125, max_jump_height = 77.00625 }
    c:allow("move", "jump")
    c:start()
    c:advance(500)
    local id = c:command("move", { move_kind = "npc", target = "目标" })
    return "queue/move-results/" .. id
end

-- 训练场中绳：离地超过 70 像素后没有脚下平台，仍需持续按上直到挂绳。
for _, gap in ipairs({ false, true }) do
    local c = Client.new()
    local a = c.character
    c.world.map_id = 104040000
    c.terrain.navigation = dofile(BOT_ROOT .. "/test/fixtures/map_104040000.lua")
    a.x, a.y, a.on_rope, a.physics.velocity.x = 640, 215, false, 125
    local path = move(c, 630, -85)
    local jump = c:expect("jump")
    c:dispatch(jump)
    a.x, a.y, a.on_ground = 674, 138, false
    if gap then
        c:tick(4000)
        assert(#c.held == 0)
    else
        c:advance(60)
        assert(c.held[1] == "up" or c.held[2] == "up")
        a.x, a.on_rope, a.physics.velocity.x = 675, true, 0
        for _, y in ipairs({ 120, 80, 40, 0, -40 }) do
            a.y = y
            c:advance(100)
            assert(c.held[1] == "up" and not c:read(path))
        end
    end
    a.x, a.y, a.on_ground, a.on_rope = 631, -85, true, false
    assert(c:wait(function() return c:read(path) end) == "ok\n")
    assert(c:count("jump") == 1 and c:expect("release").token == jump.token and #c.held == 0)
end

-- #986：从森林的 6 号平台助跑横跳，越过缺口和下降时都不能提前结束。
do
    local c = Client.new()
    local forest = dofile(BOT_ROOT .. "/test/fixtures/map_103020000.lua")
    c.world.map_id, c.terrain.navigation = forest.map_id, forest.navigation
    local a = c.character
    a.x, a.y = 3669, 335
    local path = move(c, 3464, 575)
    assert(c:expect("move").keys[1] == "left")
    a.x, a.physics.velocity.x = 3577, -125
    c:dispatch(c:expect("jump"))
    a.on_ground = false
    for _, point in ipairs({ { 3573, 318, 30 }, { 3551, 262, 180 }, { 3532, 264, 150 }, { 3487, 442, 360 } }) do
        a.x, a.y = point[1], point[2]
        c:advance(point[3])
        assert(c.held[1] == "left" and not c:read(path))
    end
    a.x, a.y, a.on_ground = 3464, 575, true
    assert(c:wait(function() return c:read(path) end) == "ok\n")
    assert(c:count("jump") == 1 and #c.held == 0)
end

-- 射手村：下跳覆盖落点时不用横向调整；从台沿走下不用起跳。
for _, downjump in ipairs({ true, false }) do
    local c = Client.new()
    local village = dofile(BOT_ROOT .. "/test/fixtures/map_100000000.lua")
    c.world.map_id, c.terrain.navigation = village.map_id, village.navigation
    local a = c.character
    a.x, a.y = downjump and 3553 or 4305, 124
    local pose = a.physics
    if not downjump then
        pose.update_id, pose.x, pose.y, pose.on_ground = 1, a.x, a.y, true
    end
    local x, y = downjump and 3553 or 4347, downjump and 394 or 184
    local path = move(c, x, y)
    local keys = c:expect("move").keys
    assert(#keys == 1 and keys[1] == (downjump and "down" or "right"))
    if downjump then
        c:dispatch(c:expect("jump"))
    else
        c:advance(2100)
        assert(c.held[1] == "right")
        pose.update_id = 71
        c:advance(60)
        assert(#c.held == 0, "普通地图走落前持续有物理更新却未移动，需要真正松键")
        c:advance(250)
        assert(c.held[1] == "right" and c:count("jump") == 0)
        a.x, pose.x, pose.on_ground = 4314, 4314, false
    end
    a.on_ground = false
    c:advance(180)
    a.x, a.y, a.on_ground = x, y, true
    assert(c:wait(function() return c:read(path) end) == "ok\n")
    assert(c:count("jump") == (downjump and 1 or 0) and #c.held == 0)
end

-- 同图门没有换图回执：必须先看到正确出口，再继续接近目标。
for _, ending in ipairs({ "arrived", "scene_changed", "timeout" }) do
    local c = Client.new()
    local village = dofile(BOT_ROOT .. "/test/fixtures/map_100000000.lua")
    c.world.map_id, c.terrain.navigation = village.map_id, village.navigation
    c.terrain.portals = {
        {
            index = 26,
            name = "hp01",
            x = -377,
            y = 273,
            type = 10,
            target_map_id = village.map_id,
            target_name = "hp01_1",
        },
        {
            index = 27,
            name = "hp01_1",
            x = 5801,
            y = 454,
            type = 10,
            target_map_id = village.map_id,
            target_name = "hp01",
        },
    }
    c.character.x, c.character.y = 5801, 454
    local path = move(c, -277, 274)
    assert(c:expect("move").keys[1] == "up")
    assert(#c:expect("move", 2).keys == 0)
    if ending == "scene_changed" then
        c:enter(village.map_id, 5801, 454)
        assert(c:wait(function() return c:read(path) end) == "rejected=scene_changed\n")
    elseif ending == "timeout" then
        c:advance(3300)
        local log = c:read("events.jsonl")
        assert(log:find('"reason":"portal_timeout"') and log:find('"kind":"jumpup"'))
        assert(c:count("move") == 3 and c.held[1] == "left")
    else
        c.character.x, c.character.y = -277, 274
        c:advance(120)
        assert(not c:read(path) and #c.held == 0)
        c.character.x = -377
        assert(c:expect("move", 3).keys[1] == "right")
        c.character.x = -277
        assert(c:wait(function() return c:read(path) end) == "ok\n")
        assert(#c.held == 0)
    end
end
