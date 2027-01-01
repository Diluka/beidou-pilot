local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local village = dofile(BOT_ROOT .. "/test/fixtures/map_100000000.lua")

local function move(x, y, follow)
    local c = Client.new()
    c.world.map_id, c.terrain.navigation = village.map_id, village.navigation
    if follow then
        c:manage("party")
        c.scene.players = { { character_id = 7, name = "目标", x = x, y = y } }
    else
        c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "目标", x = x, y = y } }
    end
    local a, p = c.character, c.character.physics
    a.movement = { max_speed = 125, max_jump_height = 77.00625 }
    a.x, a.y, a.on_rope = 4488, 454, false
    p.x, p.y, p.on_ground, p.update_id = a.x, a.y, true, 1
    c:allow("move", "jump")
    c:start()
    c:advance(500)
    if follow then
        c:command("follow", { target = "目标" })
        return c
    end
    local id = c:command("move", { move_kind = "npc", target = "目标" })
    return c, "queue/move-results/" .. id
end

local function sample(c, x, y, grounded, vy, gap)
    local a, p = c.character, c.character.physics
    a.x, a.y, a.on_ground = x, y, grounded
    p.x, p.y, p.on_ground, p.update_id = x, y, grounded, p.update_id + 1
    p.velocity.y = vy or 0
    if gap then
        c:tick(gap)
    else
        c:advance(80)
    end
end

local function land(c, i, x, landing)
    for _ = 1, 4 do
        if c:count("jump") >= i then break end
        sample(c, x, 454, true)
    end
    c:dispatch(c:expect("jump", i))
    sample(c, x, 430, false, -440)
    c:advance(280)
    sample(c, landing or x, 384, true)
    local _, done = c:read("events.jsonl"):gsub("agent/movement/edge_done", "")
    assert(done == i, "必须先确认跳上平台，不能把普通起跳失败当作回落")
end

-- 射手村：原地不动让 27→29、27→19 接近超时，改走 27→30。跳上后补走时跌落。
for _, follow in ipairs({ false, true }) do
    local c, path = move(3532, 394, follow)
    c:wait(function() return (c:read("events.jsonl") or ""):find('"to":30,', 1, true) end, 50000)
    for i, x in ipairs({ 4488, 4486, 4488 }) do
        land(c, i, x)
        -- 右侧滑出 30 的台沿，回到 27 时已离起跳点约 90px。
        sample(c, 4552, 400, false, 160)
        assert(not c:read("events.jsonl"):find("repeated_fall"), "腾空不能算回落")
        if i == 2 then sample(c, 4552, 454, true) end
        sample(c, 4580, 454, true)
        c:advance(200)
        if i < 3 then assert(c.held[1] == "left", "仍可走回起跳点重试") end
    end
    assert(c.held[1] ~= "left", "三次跳上平台又落回后，不应再走回同一起跳点")
    local log = c:read("events.jsonl")
    assert(log:find('"reason":"repeated_fall".*"kind":"rope_grab"'))
    assert(c.held[1] == "right" and c:count("jump") == 3, "同一目标应改走绳路")
    if follow then
        assert(c:read("state.json"):find('"activity":{"kind":"follow","phase":"active"}', 1, true))
        -- 换目标平台后，之前只为追赶旧站位而避让的跳跃应重新可用。
        c.scene.players[1].x, c.scene.players[1].y = 4535, 384
        land(c, 4, 4488)
        sample(c, 4520, 384, true)
        assert(#c.held == 0)
    else
        assert(not c:read(path))
    end
end

-- 跟随时换站位、短暂失联、已追到保持距离或跳至不同落点，都不算连续同跳。
for _, change in ipairs({ "move", "missing", "holding", "landing" }) do
    local c = move(4535, 384, true)
    local target = c.scene.players[1]
    for i = 1, 3 do
        land(c, i, 4488, i == 2 and change == "landing" and 4465 or nil)
        if i == 2 then
            if change == "move" then
                target.x = 4530
                c:advance(160)
                target.x = 4535
            elseif change == "missing" then
                c.scene.players = {}
                c:advance(160)
                assert(#c.held == 0)
                c.scene.players = { target }
            elseif change == "holding" then
                sample(c, 4510, 384, true)
                assert(#c.held == 0)
            end
        end
        sample(c, 4488, 400, false, 160)
        sample(c, 4488, 454, true)
    end
    land(c, 4, 4488)
    sample(c, 4520, 384, true)
    assert(#c.held == 0 and not c:read("events.jsonl"):find("repeated_fall"), change)
end

-- 一次跌落仍可重跳。连续两次后若第三次落台遇到长缺帧，复帧不能推定期间也发生了同样的跌落。
for _, falls in ipairs({ 1, 3 }) do
    local c, path = move(4520, 384)
    for i = 1, falls do
        land(c, i, 4488)
        if i == 3 then
            sample(c, 4488, 454, true, 0, 4000)
        else
            sample(c, 4488, 400, false, 160)
            sample(c, 4488, 454, true)
        end
    end
    land(c, falls + 1, 4488)
    c:wait(function() return c.held[1] == "right" end)
    sample(c, 4520, 384, true)
    assert(c:wait(function() return c:read(path) end) == "ok\n")
    assert(c:count("jump") == falls + 1 and #c.held == 0 and not c:read("events.jsonl"):find("edge_avoid"))
end
