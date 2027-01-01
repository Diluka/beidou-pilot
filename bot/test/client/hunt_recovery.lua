local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local function hunter()
    local c = Client.new()
    c:manage("hunt")
    c.character.x, c.world.facing = 150, "Right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    local nav = c.terrain.navigation
    nav.terrain_right, nav.platforms, nav.ropes, nav.walls = 1600, {}, {}, {}
    for key in pairs(nav.candidates) do
        nav.candidates[key] = {}
    end
    for i, y in ipairs({ 100, 350 }) do
        local right = i == 1 and 400 or 1600
        nav.platforms[i] = {
            index = i,
            left = 0,
            right = right,
            open_left = true,
            open_right = true,
            segments = { 0, right, y, y },
        }
    end
    c:allow("skill")
    return c
end

local function mob(id, x, y)
    return {
        object_id = id,
        template_id = 100100,
        active = true,
        can_fly = false,
        x = x,
        y = y,
        hp_source = "server_mob_hp",
        hp_sequence = 1,
        hp_percent = 100,
        attack_rect = { left = x - 12, right = x + 12, top = y - 30, bottom = y },
    }
end

local function enter_portal()
    local c = hunter()
    c.character.y = 350
    c:allow("move")
    c.terrain.portals = {
        {
            index = 1,
            name = "stairs",
            type = 2,
            x = 150,
            y = 349,
            target_map_id = c.world.map_id,
            target_name = "roof",
        },
        { index = 2, name = "roof", type = 1, x = 150, y = 99, target_map_id = 999999999, target_name = "" },
    }
    for i = 1, 9 do
        c.scene.monsters[i] = mob(i, 245 + i * 6, 100)
    end
    c.scene.monsters[10] = mob(10, 920, 350)
    c:start()
    c:advance(500)
    c:command("hunt")
    assert(c:expect("move", 1, 3000).keys[1] == "up")
    return c
end

-- 已按门就先放键、等待出口；即使目的地暂时清空也不能在入口改道。
do
    local c = enter_portal()
    local monsters = c.scene.monsters
    c.scene.monsters = { monsters[10] }
    assert(#c:expect("move", 2).keys == 0)
    c:advance(1300)
    assert(c:count("move") == 2 and c:count("skill") == 0)
    assert(not c:read("events.jsonl"):find('"reason":"field_empty"', 1, true))
    c.scene.monsters, c.character.y = monsters, 100
    c:expect("skill")
end

-- 被打落在同图门内外都要先结算损失，转向下层怪群，不沿旧指令再次按门。
for _, x in ipairs({ 250, 137, 138, 150, 162, 163 }) do
    local c = enter_portal()
    c.character.y = 100
    c:dispatch(c:expect("skill"))
    c:advance(200)
    c.character.hp = 580
    c.scene.monsters[1].hp_sequence, c.scene.monsters[1].hp_percent = 2, 95
    c:advance(200)
    c.character.hp = 595
    c:advance(200)
    c.character.hp, c.character.on_ground = 585, false
    c:advance(200)
    local before = c:count("move")
    c.character.x, c.character.y, c.character.on_ground = x, 350, true
    c:wait(function() return c.held[1] == "right" or c.held[1] == "up" end)
    c:advance(300)
    for i = before + 1, c:count("move") do
        assert(c.calls.move[i].keys[1] ~= "up", "掉层后沿旧路线按门，x=" .. x)
    end
    local events = c:read("events.jsonl")
    assert(events:find('"loss":30,"lost":true,"platform":1,"progress":0.05', 1, true))
    assert(events:find('"phase":"travel","platform":2,"reason":"landed"', 1, true))
    assert(c.held[1] == "right" and c:session("lib.combat.executor").control_released)
    if x == 150 then
        -- 下层清空、上层暂避期结束后，仍能重新走这扇门。
        c.scene.monsters[10] = nil
        c:wait(function() return c.held[1] == "up" end, 4000)
        local attacks = c:count("skill")
        c.character.y = 100
        c:expect("skill", attacks + 1)
    end
end

-- 长帧后先撤销过期输入，恢复后只准攻击新观察到的目标。
do
    local c = hunter()
    c.scene.monsters = { mob(1, 230, 100) }
    c:start()
    c:advance(500)
    c:command("hunt")
    local first = c:expect("skill")
    c:advance(300)
    c.scene.monsters = { mob(2, 240, 100) }
    c:tick(3100)
    assert(c:count("skill") == 1 and c:expect("release").token == first.token)
    assert(c:expect("skill", 2).session_id == first.session_id)
    c:wait(function() return c:read("targets.json"):find('"target_id":2') end)
end

-- 原版追赶步数增加时，连续数十秒才有一拍。不可让调度把旧输入当成出手，也不能丢请求。
do
    local c = hunter()
    c.scene.monsters = { mob(1, 230, 100) }
    c:start()
    c:advance(500)
    local id = c:command("hunt")
    local first = c:expect("skill")
    c.scene.monsters = { mob(2, 240, 100) }
    for _, seconds in ipairs({ 8, 13, 15, 18, 24, 27, 35, 45, 59 }) do
        c:tick(seconds * 1000)
        assert(c:count("skill") == 1 and #c.held == 0 and c:session(c.id).status == "running", seconds)
    end
    assert(c:expect("release").token == first.token)
    assert(not c:read("events.jsonl"):find('"agent/combat/hit"'))
    c:expect("skill", 2, 4000)
    c:wait(function() return c:read("targets.json"):find('"target_id":2') end)
    assert(c:read("targets.json"):find('"request_id":"' .. id .. '"'))
end

-- 调度会话退出后，旧执行体必须停手，重建后才可继续同一请求。
do
    local c = hunter()
    c.scene.monsters = { mob(1, 230, 100) }
    c:start()
    c:advance(500)
    local id = c:command("hunt")
    local first = c:expect("skill")
    local scheduler = c:session("lib.agent.scheduler").id
    c:cancel(scheduler)
    assert(c:expect("release").token == first.token)
    local next_attack = c:expect("skill", 2, 4000)
    assert(next_attack.session_id ~= first.session_id and c:session("lib.agent.scheduler").id ~= scheduler)
    c:advance(1200)
    assert(c:read("targets.json"):find('"request_id":"' .. id .. '"'))
    c:manage()
    c:advance(1500)
    assert(c:session("lib.combat.executor").control_released and c:read("targets.json"):find("hunt_disabled"))
end
