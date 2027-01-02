local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local route = "G\t101000000\nL\t103000000\t101000000\teast\t60,110\t\nend\n"

local function travel(change)
    local c = Client.new()
    c:manage("travel")
    c.world.instance_id = "mock-client"
    c.terrain.portals = { { index = 3, name = "east", x = 60, y = 110, target_map_id = 101000000, type = 2 } }
    if change then
        c.character.x = 60
        change(c.terrain.portals[1], c.terrain.portals, c)
    end
    c:start(true)
    c:advance(500)
    c:command("move", { id = "travel", move_kind = "map", target = 101000000 })
    local header = c:wait(function() return c:read("agent-routes.request") end)
    assert(header:match("^R1\tmock%-client\t" .. c.id .. "\t42\t1\t103000000\t%d+\t1\tfull\t101000000\n$"))
    return c, header
end

local function result(c, status)
    c:wait(
        function()
            return (c:read("events.jsonl") or ""):find('"request_id":"travel","status":"' .. status .. '"', 1, true)
        end,
        4000
    )
    assert(#c.held == 0 and c:session("lib.movement.executor").control_released)
end

-- 码头规模的地形：远处的绳梯与平台不能耗尽本拍预算，近处下跳后仍能按门并确认入图。
do
    local c, header = travel(function(_, portals, client)
        local nav = client.terrain.navigation
        local function floor(x, y)
            local index = #nav.platforms + 1
            nav.platforms[index] = {
                index = index,
                left = x,
                right = x + 100,
                open_left = true,
                open_right = true,
                segments = { x, x + 100, y, y },
            }
        end
        floor(0, -120)
        client.character.y = -120
        for i = 2, 74 do
            local x = i * 240
            for y = -200, 200, 200 do
                floor(x, y)
            end
            nav.ropes[i] = { index = i, x = x + 50, y1 = -200, y2 = 200, platforms = {} }
            nav.terrain_right = x + 100
        end
        -- 有同图门时还要比较实际落点到门口的步行代价。
        portals[2] = { index = 4, name = "a", x = 500, y = 0, type = 1, target_name = "b", target_map_id = 103000000 }
        portals[3] = { index = 5, name = "b", x = 740, y = 0, type = 0 }
    end)
    c:allow("move", "jump")
    c:write("agent-routes.result", header .. route)
    assert(c:expect("move").keys[1] == "down")
    c:dispatch(c:expect("jump"))
    c.character.on_ground = false
    c:advance(180)
    c.character.y, c.character.on_ground = 100, true
    c:wait(function() return c.held[1] == "up" end)
    c:wait(function() return #c.held == 0 end)
    c:enter(101000000, 10, 100)
    result(c, "arrived")
end

-- 远门需要实际展开整排平台与绳路。续算时保持松键；同平台惯性滑行不能让搜索反复重启。
for _, cancel in ipairs({ false, true }) do
    local c, header = travel(function(_, _, client)
        local nav = client.terrain.navigation
        nav.platforms, nav.ropes, nav.walls = {}, {}, {}
        nav.candidates = { walk = {}, step = {}, jumpup = {}, drop = {}, rope = {} }
        local walk = nav.candidates.walk
        for i = 1, 240 do
            local x = (i - 1) * 100
            nav.platforms[i] = {
                index = i,
                left = x,
                right = x + 100,
                open_left = true,
                open_right = true,
                segments = { x, x + 100, 100, 100 },
            }
            if i > 1 then
                for _, value in ipairs({ i, i - 1, x, x - 10, 0 }) do
                    walk[#walk + 1] = value
                end
            end
            if i % 3 == 0 then
                nav.ropes[#nav.ropes + 1] = { index = i, x = x + 50, y1 = -80, y2 = 80, platforms = {} }
            end
        end
        nav.terrain_right = 24000
        client.character.x = 23990
    end)
    c:allow("move")
    c:write("agent-routes.result", header .. route)
    c:wait(function() return (c:read("events.jsonl") or ""):find('"phase":"replanning"', 1, true) end)
    assert(#c.held == 0)
    if cancel then
        local stop = c:command("stop")
        c:wait(function() return c:read("queue/done/" .. stop) end)
        c:advance(2000)
        assert(c:count("move") == 0 and #c.held == 0, "取消后不能恢复旧路径")
    else
        for _ = 1, 80 do
            c.character.x = c.character.x - 1
            c:advance(40)
            if c.held[1] then break end
        end
        assert(c.held[1] == "left", "在单拍预算内续算完成后应向门口出发")
    end
end

-- 传送操作回报本段不通；即使下一次查路仍推荐直达，也应改走两段普通门。
do
    local c = Client.new()
    c:manage("travel", "paid_travel")
    c.terrain.portals = { { index = 3, name = "east", x = 60, y = 110, target_map_id = 101000000, type = 2 } }
    c:start({
        agent_maintenance = true,
        agent_resume = {
            character_id = 42,
            previous_session = ("a"):rep(32),
            operation = { kind = "teleport", destination = 102000000 },
            resume = { kind = "move", id = "travel", target = 102000000 },
            result = {
                ok = false,
                status = "blocked",
                reason = "teleport_blocked",
                map_id = 103000000,
                scene_generation = 1,
            },
        },
    })
    local header = c:wait(function() return c:read("agent-routes.request") end)
    c:write(
        "agent-routes.result",
        header
            .. "G\t102000000\nL\t103000000\t101000000\teast\t60,110\t\nL\t101000000\t102000000\tnext\t60,110\t\nT\t102000000\t800\ttown\nend\n"
    )
    c:allow("move")
    assert(c:expect("move").keys[1] == "right" and not c:read("agent-operation.request"))
end

for _, status in ipairs({ "arrived", "unexpected_destination", "portal_result_unconfirmed" }) do
    local c, header = travel()
    c:write("agent-routes.result", "other\n" .. route)
    c:advance(200)
    c:allow("move")
    c:write("agent-routes.result", header .. route)
    assert(c:expect("move").keys[1] == "right")
    c.character.x, c.character.physics.velocity.x = 60, 20
    assert(#c:expect("move", 2).keys == 0)
    c:advance(250)
    assert(c:count("move") == 2, "滑行未停稳时不能按门")
    c.character.physics.velocity.x = 0
    assert(c:expect("move", 3).keys[1] == "up")
    assert(#c:expect("move", 4).keys == 0)
    if status == "arrived" then
        c:enter(101000000, 10, 100)
    elseif status == "unexpected_destination" then
        c:enter(102000000, 10, 100)
    elseif status == "portal_result_unconfirmed" then
        c.world.map_id = 101000000
    end
    result(c, status)
    assert(c:count("move") == 4, "离开原图后不能再按门")
end

-- 门悬在台边，离可站点只差 4 像素时还在激活窗外。继续靠近，不能直接报失败或按上。
do
    local c, header = travel(function(_, _, client)
        local floor = client.terrain.navigation.platforms[1]
        floor.right, floor.segments[2] = 41, 41
        client.character.x = 34
    end)
    c:allow("move")
    c:write("agent-routes.result", header .. route)
    c:advance(500)
    assert(c.held[1] == "right", c:read("queue/move-results/travel"))
    c.character.x = 38
    c:wait(function() return c.held[1] == "up" end)
    c:wait(function() return #c.held == 0 end)
    assert(not c:read("queue/move-results/travel"))
    c:enter(101000000, 10, 100)
    result(c, "arrived")
end

-- 接近途中已实际到图，无需用上键受理证明到达。
do
    local c, header = travel()
    c:allow("move")
    c:write("agent-routes.result", header .. route)
    assert(c:expect("move").keys[1] == "right")
    c:enter(101000000, 10, 100)
    result(c, "arrived")
    assert(c:count("move") == 2 and #c.calls.move[2].keys == 0)
end

for _, outcome in ipairs({ "retry", "stop", "overlap", "late", "missing" }) do
    local c, header = travel(function(_, portals, client)
        client.character.physics.update_id = 100
        if outcome == "missing" then client.character.physics.update_id = nil end
        if outcome == "overlap" then portals[2] = { name = "other", x = 85, y = 100, type = 2 } end
    end)
    c:allow("move")
    c:write("agent-routes.result", header .. route)
    assert(c:expect("move").keys[1] == "up")
    assert(#c:expect("move", 2).keys == 0)
    c:advance(3200)
    assert(c:count("move") == 2, "旧物理帧不能补按")
    c.character.physics.update_id = 200
    if outcome == "missing" then
        c:advance(1200)
        assert(c:count("move") == 2, "缺读恢复首帧不能补按")
        c.character.physics.update_id = 201
        assert(c:expect("move", 3).keys[1] == "up")
        c:enter(101000000, 10, 100)
        result(c, "arrived")
    elseif outcome == "retry" then
        c.character.x = 10
        assert(c:expect("move", 3).keys[1] == "right")
        c.character.x = 60
        assert(#c:expect("move", 4).keys == 0)
        assert(c:expect("move", 5).keys[1] == "up")
        c:enter(101000000, 10, 100)
        result(c, "arrived")
    elseif outcome == "stop" then
        c:command("stop")
        c:advance(3000)
        assert(c:count("move") == 2 and #c.held == 0)
    elseif outcome == "overlap" then
        c.character.x = 61
        result(c, "portal_activation_ambiguous")
        assert(c:count("move") == 2)
    else
        c.world.ready = false
        c:advance(3300)
        c.world.ready = true
        c:enter(101000000, 10, 100)
        result(c, "arrived")
        assert(c:count("move") == 2)
    end
end

for _, case in ipairs({
    { "portal_missing", function(p) p.name = "west" end },
    { "portal_mismatch", function(p) p.script = "pay" end },
    { "portal_mismatch", function(p) p.x = 61 end },
    { "portal_mismatch", function(p) p.target_map_id = 102000000 end },
    { "portal_mismatch", function(p) p.type = 0 end },
    { "portal_mismatch", function(p) p.malformed = true end },
    { "portal_ambiguous", function(p, portals) portals[2] = p end },
    {
        "portal_activation_ambiguous",
        function(_, portals) portals[2] = { name = "other", x = 65, y = 100, type = 2 } end,
    },
}) do
    local c, header = travel(case[2])
    c:write("agent-routes.result", header .. route)
    result(c, case[1])
end

for _, body in ipairs({
    "return {}\n",
    "G\t101000000\n",
    "G\t102000000\nend\n",
    "G\t101000000\nL\t103000000\t102000000\teast\t60,110\t\nend\n",
    "G\t101000000\nL\t103000000\t101000000\teast\t60,a\t\nend\n",
}) do
    local c, header = travel()
    c:write("agent-routes.result", header .. body)
    result(c, "invalid_route_response")
end

do
    local c, header = travel()
    c:write("agent-routes.result", header .. "error\tnative_observation_timeout\n")
    result(c, "native_observation_timeout")
end

do
    local c, header = travel()
    local stop = c:command("stop")
    c:wait(function() return c:read("queue/done/" .. stop) end)
    assert(not c:read("agent-routes.request"))
    c:write("agent-routes.result", header .. route)
    c:advance(500)
    assert(not (c:read("events.jsonl") or ""):find("agent/movement/accept"))
end
