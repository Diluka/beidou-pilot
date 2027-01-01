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

-- 无攻击技能时仍需有可核对的实装和目标。
do
    local c = setup()
    c.character.skills = {}
    c.inventory.equipped = { { slot = -11, item_id = 1999999 } }
    local rejected = receipt(c, area(c), "rejected")
    assert(rejected == "rejected=weapon_unknown\n", rejected)
    c.scene.monsters = {}
    assert(receipt(c, area(c), "rejected") == "rejected=target_not_found\n")
    c.scene.monsters_complete = false
    assert(receipt(c, area(c), "rejected") == "rejected=monsters_incomplete\n")
end

-- 生命很低但能支付技能消耗时继续攻击，耗尽法力后放键。
do
    local c = setup()
    c:allow("skill")
    c.character.hp = 1
    local id = c:command("combat", { mode = "objects", object_ids = "7" })
    local cast = c:expect("skill")
    c:wait(function() return c:read("state.json"):match('"activity":(%b{})'):find('"target_id":7') end)
    c.character.mp = 3
    assert(receipt(c, id) == "rejected=mp_insufficient\n")
    assert(c:read("state.json"):find('"activity":{"kind":"idle","phase":"idle"}', 1, true))
    assert(c:expect("release").token == cast.token and c:count("skill") == 1)
    assert(receipt(c, area(c), "rejected") == "rejected=mp_insufficient\n")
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

-- 拒绝、没等到回执、血条暂时没变或不可读，都不能把正常站位记成死区。
for _, feedback in ipairs({ "denied", "rejected", "absent", "dispatched", "unknown_hp" }) do
    local c = setup()
    c:allow("skill", "move")
    if feedback == "denied" then c.deny.skill = "input_busy" end
    if feedback == "unknown_hp" then c.scene.monsters[1].hp_percent = nil end
    local id = area(c)
    local cast = c:expect("skill")
    if feedback == "denied" then
        assert(not cast.token and cast.denied == "input_busy")
    elseif feedback == "rejected" then
        c:reject(cast, "native_skill_rejected")
    elseif feedback ~= "absent" then
        c:dispatch(cast)
    end
    c:advance(3400)
    assert(not event(c, "dead_zone") and not event(c, "dead_zone_blocked") and not event(c, "hit"), feedback)
    assert(c:count("move") == 0 and not c:read("queue/move-results/" .. id))
    if feedback == "denied" then
        c.deny.skill = nil
        assert(c:expect("skill", c:count("skill") + 1).token)
    end
    c.scene.monsters[1].hp_percent = 90
    c:advance(1200)
    c.scene.monsters[1].hp_percent = 80
    c:wait(function() return event(c, "hit") end)
    c.scene.monsters = {}
    assert(receipt(c, id) == "ok\n")
end

-- 本人同技能同对象的新增正伤害可作进展，但不冒充服务器掉血。旧记录不能反复续期。
for _, matching in ipairs({ true, false }) do
    local c = setup()
    c:allow("skill")
    local ring = {
        status = "ok",
        character_id = c.character.id,
        map_id = c.world.map_id,
        scene_generation = 1,
        first_seq = 1,
        last_seq = 0,
        events = {},
        observed_at_ms = 1700000000000,
    }
    c.local_attacks = ring
    local id = area(c)
    local cast = c:expect("skill")
    c:advance(8000)
    c.character.mp = 180
    ring.observed_at_ms = 1700000000000 + c.now
    local function record(skill, object, damage)
        ring.last_seq = ring.last_seq + 1
        ring.events[ring.last_seq] = {
            seq = ring.last_seq,
            at_ms = ring.observed_at_ms,
            skill_id = skill,
            parsed = true,
            targets = { { object_id = object, hits = { damage } } },
        }
    end
    record(cast.skill_id, 7, 0)
    record(2001004, 7, 10)
    record(cast.skill_id, matching and 7 or 8, 10)
    c:advance(8000)
    assert(not event(c, "hit"))
    assert((not c:read("queue/move-results/" .. id)) == matching)
    if matching then c:advance(9000) end
    assert(receipt(c, id) == "rejected=attack_stalled\n" and #c.held == 0)
end
