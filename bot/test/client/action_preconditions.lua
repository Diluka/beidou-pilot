local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

-- 本拍刚超过无进展期限，先核实清场、掉血和本人的新伤害，再决定是否仍需停手。
for _, outcome in ipairs({ "cleared", "hp", "local_hit", "stalled", "missing" }) do
    local c = Client.new()
    c:manage("hunt")
    c:allow("skill")
    c.world.facing = "right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    local target = {
        object_id = 7,
        template_id = 100101,
        x = 85,
        y = 100,
        active = true,
        hp_percent = 100,
        attack_rect = { left = 69, right = 101, top = 60, bottom = 100 },
    }
    c.scene.monsters = { target }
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
    c:start()
    c:advance(500)
    local id = c:command("combat", { mode = "objects", object_ids = "7" })
    local cast = c:expect("skill")
    c:dispatch(cast)
    local result = "queue/move-results/" .. id
    if outcome == "missing" then
        -- 名单缺失的十秒不能算作久攻不下，也不能清空之前已等的八秒。
        c:advance(8000)
        c.scene.monsters, c.scene.monsters_complete = {}, false
        c:advance(10000)
        assert(not c:read(result) and c:expect("release").token == cast.token)
        c.scene.monsters, c.scene.monsters_complete = { target }, true
        c:advance(500)
        assert(not c:read(result) and c:count("skill") == 2, c:read(result))
        c:advance(7500)
        assert(c:read(result) == "rejected=attack_stalled\n" and #c.held == 0)
        goto continue
    end
    c:advance(14900)
    assert(not c:read(result) and c:count("release") == 0)
    if outcome == "cleared" then
        c.scene.monsters = {}
    elseif outcome == "hp" then
        target.hp_percent = 80
    elseif outcome == "local_hit" then
        ring.observed_at_ms = 1700000000000 + c.now
        ring.last_seq = 1
        ring.events[1] = {
            seq = 1,
            at_ms = ring.observed_at_ms,
            skill_id = cast.skill_id,
            parsed = true,
            targets = { { object_id = target.object_id, hits = { 10 } } },
        }
    end
    c:tick(200)
    if outcome == "hp" or outcome == "local_hit" then
        c:advance(500)
        assert(not c:read(result) and c:count("release") == 0, outcome .. ": " .. tostring(c:read(result)))
        c.scene.monsters = {}
    end
    local receipt = c:wait(function() return c:read(result) end)
    assert(receipt == (outcome == "stalled" and "rejected=attack_stalled\n" or "ok\n"), outcome .. ": " .. receipt)
    assert(c:expect("release").token == cast.token and c:count("skill") == 1)
    ::continue::
end
