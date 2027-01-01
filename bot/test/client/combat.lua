local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local function mob(id, x, template)
    return {
        object_id = id,
        template_id = template or 100101,
        x = x,
        y = 100,
        active = true,
        hp_percent = 100,
        attack_rect = { left = x - 16, right = x + 16, top = 60, bottom = 100 },
    }
end

local function setup()
    local c = Client.new()
    c:manage("hunt")
    c.world.facing = "right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = {
        ["2001004"] = { level = 1, resource = { mpCon = 6, mad = 20 } },
        ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } },
    }
    c.scene.monsters = { mob(7, 85) }
    c:start()
    c:advance(500)
    return c
end

local function area(c, mode, filter)
    return c:command("combat", {
        mode = mode,
        region_left = 0,
        region_top = 0,
        region_right = 300,
        region_bottom = 200,
        map_id = c.world.map_id,
        mob_ids = filter,
    })
end

local function receipt(c, id, dir)
    return c:wait(function() return c:read("queue/" .. (dir or "move-results") .. "/" .. id) end)
end

local function event(c, name)
    for line in (c:read("events.jsonl") or ""):gmatch("[^\n]+") do
        if line:find('"type":"agent/combat/' .. name .. '"', 1, true) then return line end
    end
end

-- 近处异种怪不参与。选中目标消失时，单次战斗结束，连续战斗改打另一种许可目标。
for _, mode in ipairs({ "area_single", "area_continuous" }) do
    local c = setup()
    c:allow("skill")
    c.scene.monsters = { mob(1, 65, 100100), mob(2, 90), mob(3, 80, 130101) }
    local id = area(c, mode, "100101,130101")
    local cast = c:expect("skill")
    assert(cast.skill_id == 2001005 and receipt(c, id, "done") == "ok\n")
    assert(event(c, "attack"):find('"target_id":3,'))
    c:dispatch(cast)
    c.scene.monsters[3].hp_percent = 70
    c:wait(function() return event(c, "hit") end)
    c.scene.monsters[3] = nil
    c:advance(600)
    if mode == "area_continuous" then
        assert(not c:read("queue/move-results/" .. id))
        c.scene.monsters[2] = mob(2, 305)
        assert(receipt(c, id) == "rejected=target_left_region\n")
    else
        assert(receipt(c, id) == "ok\n")
    end
    assert(c:expect("release").token == cast.token)
end

-- 指定对象模式不改打近处的怪；目标暂时不可见不足以认定清场。
do
    local c = setup()
    c:allow("skill")
    c.scene.monsters[1].can_fly = true
    c.scene.monsters[2] = mob(9, 70)
    local id = c:command("combat", { mode = "objects", object_ids = "7" })
    local cast = c:expect("skill")
    local attack = event(c, "attack")
    assert(attack:find('"target_id":7,') and attack:find('"can_fly":true'))
    -- 未开启聊天。近处的 9 和刚受理的命令都不能替代执行体反馈。
    assert(not c:read("state.json"):match('"activity":(%b{})'):find("target_id"))
    local fight = ('"activity":{"combat_session_id":"%s","kind":"combat","phase":"fight","target_id":7}'):format(
        c:session("lib.combat.executor").id
    )
    c:wait(function() return c:read("state.json"):find(fight, 1, true) end)
    c.scene.monsters, c.scene.monsters_complete = { mob(9, 70) }, false
    assert(c:expect("release").token == cast.token)
    c:advance(400)
    assert(not c:read("queue/move-results/" .. id))
    c.scene.monsters_complete = true
    assert(receipt(c, id) == "ok\n" and c:count("skill") == 1)
end

-- 换请求或重进同图时，上一轮角色级战斗反馈尚未过期；同一对象号也可能已经复用。
for _, change in ipairs({ "request", "scene" }) do
    local c = setup()
    c:allow("skill")
    area(c, "area_continuous", "100101")
    c:expect("skill")
    c:wait(function() return c:read("state.json"):match('"activity":(%b{})'):find('"target_id":7') end)
    if change == "request" then
        c.scene.monsters[2] = mob(8, 90)
        local replacement = c:command("combat", { mode = "objects", object_ids = "8" })
        assert(receipt(c, replacement, "done") == "ok\n")
        assert(c:read("state.json"):find('"activity":{"kind":"combat","phase":"starting"}', 1, true))
        c:wait(function() return c:read("state.json"):match('"activity":(%b{})'):find('"target_id":8') end)
    else
        c.scene.monsters = { mob(7, 85, 130101) }
        c:enter(c.world.map_id, 10, 100)
        c:tick(250)
        local state = c:read("state.json")
        assert(state:find('"scene_generation":2') and not state:match('"activity":(%b{})'):find("target_id"), state)
    end
end

-- 未学技能、缺蓝、没有目标不接受指令，不能回退到普通攻击。
do
    local c = setup()
    c.character.skills = {}
    assert(receipt(c, area(c), "rejected") == "rejected=no_attack_skill\n")
    c.scene.monsters = {}
    assert(receipt(c, area(c), "rejected") == "rejected=target_not_found\n")
    c.scene.monsters_complete = false
    assert(receipt(c, area(c), "rejected") == "rejected=monsters_incomplete\n")
end

for _, reason in ipairs({ "mp_insufficient", "hp_floor" }) do
    local c = setup()
    c:allow("skill")
    local id = c:command("combat", { mode = "objects", object_ids = "7", hp_floor = 0.5 })
    local cast = c:expect("skill")
    c:wait(function() return c:read("state.json"):match('"activity":(%b{})'):find('"target_id":7') end)
    if reason == "hp_floor" then
        c.character.hp = 300
    else
        c.character.mp = 3
    end
    assert(receipt(c, id) == "rejected=" .. reason .. "\n")
    assert(c:read("state.json"):find('"activity":{"kind":"idle","phase":"idle"}', 1, true))
    assert(c:expect("release").token == cast.token and c:count("skill") == 1)
    if reason == "mp_insufficient" then assert(receipt(c, area(c), "rejected") == "rejected=mp_insufficient\n") end
end

-- 复帧后目标已绕到背后：撤技能，转向成功再出手，取消后不再补发。
do
    local c = setup()
    c:allow("skill", "move")
    local id = c:command("combat", { mode = "objects", object_ids = "7" })
    local first = c:expect("skill")
    c.character.x, c.scene.monsters = 90, { mob(7, 10) }
    c:tick(106000)
    assert(not c:read("state.json"):match('"activity":(%b{})'):find("target_id"))
    assert(c:expect("release").token == first.token)
    assert(c:expect("move").keys[1] == "left" and c:count("skill") == 1)
    c.world.facing = "left"
    local second = c:expect("skill", 2)
    local stop = c:command("stop")
    assert(receipt(c, stop, "done") == "ok\n")
    c:advance(500)
    assert(c:expect("release", 2).token == second.token and #c.held == 0 and c:count("skill") == 2)
    assert(c:session("lib.combat.executor").control_released)
end

-- 三个完整观察窗未掉血才阻止原地重试；血量未知不能学习死区。
for _, known in ipairs({ true, false }) do
    local c = setup()
    c:allow("skill", "move")
    if not known then c.scene.monsters[1].hp_percent = nil end
    area(c)
    local cast = c:expect("skill")
    c:dispatch(cast)
    c:advance(2500)
    assert(not event(c, "dead_zone"))
    c:advance(900)
    if known then
        assert(event(c, "dead_zone") and event(c, "dead_zone_blocked"))
        assert(c:expect("release").token == cast.token)
    else
        assert(not event(c, "dead_zone") and not event(c, "hit"))
    end
end
