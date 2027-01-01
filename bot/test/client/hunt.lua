local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local function mage()
    local c = Client.new()
    c:manage("hunt")
    c.world.facing = "Right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c:allow("skill")
    return c
end

local function mob(id, x, template)
    return {
        object_id = id,
        template_id = template or 100100,
        x = x,
        y = 100,
        active = true,
        can_fly = false,
        hp_source = "server_mob_hp",
        hp_percent = 100,
        hp_sequence = 1,
        attack_rect = { left = x - 12, right = x + 12, top = 70, bottom = 100 },
    }
end

-- 只追指定类型，不绑定最初的对象号；列表不完整期间暂停，恢复后重选。
do
    local c = mage()
    c.scene.monsters = { mob(1, 60), mob(2, 89, 100101) }
    c.scene.monsters_complete = false
    c:start()
    c:advance(500)
    assert(c:read("state.json"):find('"activity":{"kind":"idle","phase":"idle"}', 1, true))
    local id = c:command("hunt", { map_id = c.world.map_id, mob_ids = "100101" })
    c:advance(1200)
    assert(c:read("queue/done/" .. id) == "ok\n" and c:count("skill") == 0)
    local activity = assert(c:read("state.json"):match('"activity":(%b{})'))
    assert(activity:find('"kind":"hunt"') and not activity:find("target_id") and not activity:find("fight"), activity)
    c.scene.monsters_complete = true
    local first = c:expect("skill")
    assert(first.skill_id == 2001005)
    c:dispatch(first)
    c.character.mp = 180
    c:wait(function() return c:read("targets.json"):find('"target_id":2') end)
    local fight = ('"activity":{"combat_session_id":"%s","kind":"hunt","phase":"fight","target_id":2}'):format(
        c:session("lib.combat.executor").id
    )
    c:wait(function() return c:read("state.json"):find(fight, 1, true) end)
    assert(c:read("targets.json"):find('"hits":0'))
    c.scene.monsters[2].hp_percent, c.scene.monsters[2].hp_sequence = 75, 2
    c:wait(function() return c:read("targets.json"):find('"hits":1') end)
    c.scene.monsters[2] = nil
    assert(c:expect("release").token == first.token)
    c:advance(1600)
    assert(c:count("skill") == 1)
    assert(not c:read("state.json"):match('"activity":(%b{})'):find("target_id"))
    c.scene.monsters[2] = mob(3, 80, 100101)
    assert(c:expect("skill", 2, 3000).skill_id == 2001005)
    c:wait(function() return c:read("targets.json"):find('"target_id":3') end)
    local stop = c:command("stop")
    c:wait(function() return c:read("queue/done/" .. stop) end)
    assert(c:read("state.json"):find('"activity":{"kind":"idle","phase":"idle"}', 1, true))
    assert(c:expect("release", 2).token == c.calls.skill[2].token)
    c:advance(1200)
    assert(c:read("queue/done/" .. stop) == "ok\n" and c:count("skill") == 2)
    assert(c:session("lib.combat.executor").control_released and c:read("targets.json"):find('"reason":"cancelled"'))
    assert(c:read("state.json"):find('"activity":{"kind":"idle","phase":"idle"}', 1, true))
end

-- 正在交战时突然残血，药已派发但还没回血；恢复后同一轮继续攻击新目标。
do
    local c = mage()
    c:manage("hunt", "potions")
    c:write("agent-supply.tsv", "2\t2120000\t1\t0\n2000002\t100\t0\t300\t0\t0\t0\n")
    c.inventory.items = { { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 3 } }
    c.scene.monsters = { mob(1, 60) }
    c:start()
    c:advance(500)
    local id = c:command("hunt")
    c:dispatch(c:expect("skill"))
    c:allow("use_item")
    c.character.hp = 100
    local red = c:expect("use_item")
    assert(red.item_id == 2000002)
    c:dispatch(red)
    c.inventory.items[1].quantity = 2
    c.scene.monsters = {}
    c:advance(600)
    c.character.hp = 400
    c.scene.monsters = { mob(2, 80) }
    assert(c:expect("skill", 2, 3000).skill_id == 2001005)
    c:wait(function() return c:read("targets.json"):find('"target_id":2') end)
    assert(c:read("targets.json"):find('"request_id":"' .. id .. '"', 1, true) and c:count("use_item") == 1)
end

-- 只选耗血群攻时，支付不了本次消耗就不能出手。只有托管用药才等待恢复。
for _, potions in ipairs({ false, true }) do
    local c = Client.new()
    c:manage("hunt")
    if potions then c:manage("hunt", "potions") end
    c.world.facing, c.character.hp = "Right", 8
    c.character.attack_profile = { family = "mace", weapon_id = 1322005, action_set = 1, move_action = 2 }
    c.character.skills = { ["1001005"] = { level = 1, resource = { mpCon = 6, hpCon = 8, damage = 72, mobCount = 6 } } }
    c.inventory.status, c.inventory.equipped = "ok", { { slot = -11, item_id = 1322005 } }
    c.scene.monsters = { mob(1, 60) }
    c:start()
    c:advance(500)
    local id = c:command("hunt", { area_skill_id = 1001005 })
    c:advance(800)
    assert(c:count("skill") == 0)
    if potions then
        assert(c:read("queue/done/" .. id) == "ok\n" and c:read("targets.json"):find("hp_insufficient"))
        c:allow("skill")
        c.character.hp = 9
        assert(c:expect("skill").skill_id == 1001005)
    else
        assert(c:read("queue/rejected/" .. id) == "rejected=hp_insufficient\n")
    end
end

-- 同一次狩猎按可覆盖数量切单攻、群攻；耗尽 MP 后不能自动重启。
do
    local c = mage()
    c.character.job, c.character.level = 212, 130
    c.character.skills["2111002"] = { level = 5, resource = { mpCon = 24, mad = 70, mobCount = 6 } }
    c.scene.monsters = { mob(1, 80) }
    c:start()
    c:advance(500)
    c:command("hunt", { skill_id = 2001005, area_skill_id = 2111002 })
    assert(c:expect("skill").skill_id == 2001005)
    c.scene.monsters[2] = mob(2, 90)
    assert(c:expect("skill", 2).skill_id == 2111002)
    c.scene.monsters[2] = nil
    assert(c:expect("skill", 3).skill_id == 2001005)
    c.character.mp = 0
    c:advance(1500)
    assert(c:read("targets.json"):find("mp_insufficient") and c:session("lib.combat.executor").control_released)
    c.character.mp = 200
    c:advance(1500)
    assert(c:count("skill") == 3 and c:read("targets.json"):find('"phase":"stopped"'))
end

-- 远处怪群引导转场；换图或停止都要撤掉本会话的按键。
for _, reason in ipairs({ "map_changed", "cancelled" }) do
    local c = mage()
    local nav = c.terrain.navigation
    nav.terrain_right, nav.walls, nav.ropes = 1200, {}, {}
    nav.platforms = {
        {
            index = 1,
            left = 0,
            right = 1200,
            open_left = true,
            open_right = true,
            segments = { 0, 1200, 100, 100 },
        },
    }
    for k in pairs(nav.candidates) do
        nav.candidates[k] = {}
    end
    c.character.movement = { max_speed = 125, max_jump_height = 75 }
    c:allow("move")
    c.character.hp = 1
    c.scene.monsters = { mob(1, 920), mob(2, 935) }
    c:start()
    c:advance(500)
    c:command("hunt")
    assert(c:expect("move", 1, 3000).keys[1] == "right")
    if reason == "map_changed" then
        c:enter(102000000, 10, 100)
    else
        c:command("stop")
    end
    assert(#c:expect("move", 2).keys == 0)
    c:advance(1500)
    assert(#c.held == 0 and c:count("move") == 2 and c:count("skill") == 0)
    assert(c:read("targets.json"):find(reason))
end

-- 群体治愈的伤害只计算明确标为亡灵的怪，模板不代替现场标记。
do
    local c = mage()
    c.world.instance_id = "mock-client"
    c.character.job, c.character.level = 231, 80
    c.character.on_rope, c.character.buffs_status, c.character.buffs = false, "ok", {}
    c.character.party = { status = "none", generation = 1 }
    c.character.skills["2301002"] = { level = 30, resource = { mpCon = 24, mobCount = 6 } }
    c.inventory.equipped = { { slot = -11, item_id = 1372016 } }
    c:write("agent-condition.tsv", "1\t2\n2301002\t30\tmpCon=24\n2001005\t20\tmpCon=20\tmad=40\n")
    local a, b = mob(11, 75, 3230101), mob(12, 89, 3230101)
    a.undead, b.undead = true, true
    c.scene.monsters = { a, b }
    c:start()
    c:advance(500)
    c:command("hunt")
    assert(c:expect("skill").skill_id == 2301002)
    b.undead = nil
    assert(c:expect("skill", 2).skill_id == 2001005)
end

local function crossbow(x)
    local c = Client.new()
    c:manage("hunt")
    c.world.facing, c.attack_terrain = "Right", true
    c.character.job, c.character.level = 320, 45
    c.character.attack_profile = { family = "crossBow", weapon_id = 1462003, action_set = 4, move_action = 8 }
    c.character.skills = {
        ["3000002"] = { level = 8 },
        ["3001005"] = { level = 4, resource = { mpCon = 10, damage = 98, bulletCount = 2 } },
    }
    c.inventory.equipped = { { slot = -11, item_id = 1462003 } }
    c.inventory.capacities = { ["1"] = 24, ["2"] = 24 }
    c.inventory.items = { { item_id = 2061000, quantity = 400 }, { item_id = 2060000, quantity = 100 } }
    c.scene.monsters = { mob(8, x) }
    c:allow("skill")
    c:start()
    c:advance(500)
    return c
end

-- 未开补货。缺读只撤输入，原请求恢复；完整背包只剩一支弩箭时才结束双发攻击。
for _, kind in ipairs({ "combat", "hunt" }) do
    local c = crossbow(kind == "hunt" and 35 or 85)
    local id = c:command(kind, kind == "combat" and { mode = "objects", object_ids = "8", skill_id = 3001005 } or {})
    local cast = c:expect("skill")
    local inv, ch = c.inventory, c.character
    local profile, skills, passive, items = ch.attack_profile, ch.skills, ch.skills["3000002"], inv.items
    local gaps = { "consumables", "inventory", "profile", "skills", "passive" }
    for i, missing in ipairs(gaps) do
        if missing == "consumables" then
            inv.capacities["2"], inv.unavailable, inv.items = nil, { "Inventory array unavailable: 2" }, {}
        elseif missing == "inventory" then
            inv.status = "unavailable"
        elseif missing == "profile" then
            ch.attack_profile = nil
        elseif missing == "skills" then
            ch.skills, ch.skills_complete = nil, false
        else
            ch.skills["3000002"], ch.skills_complete = nil, false
        end
        c:tick(100)
        assert(c:count("release") == i and c.calls.release[i].token == cast.token, kind .. ":" .. missing)
        inv.capacities["2"], inv.unavailable, inv.items, inv.status = 24, {}, items, "ok"
        ch.attack_profile, ch.skills, skills["3000002"], ch.skills_complete = profile, skills, passive, true
        if i == #gaps then items[1].quantity = 2 end
        cast = c:expect("skill", i + 1)
        assert(cast.skill_id == 3001005 and not c:read("queue/move-results/" .. id))
    end
    c.inventory.items[1].quantity = 1
    assert(c:expect("release", #gaps + 1).token == cast.token)
    c:advance(1200)
    local outcome = c:read(kind == "hunt" and "targets.json" or "queue/move-results/" .. id)
    assert(outcome:find("projectile_ammo_unverified") and c:count("skill") == #gaps + 1)
end

-- 缺读时新手选命令不能覆盖已核实目标。当前命令仍等消耗栏恢复后继续。
do
    local c = crossbow(35)
    local id = c:command("hunt")
    c:expect("skill")
    c.inventory.capacities["2"] = nil
    local other = c:command("combat", { mode = "objects", object_ids = "8", skill_id = 3001005 })
    c:advance(500)
    assert(c:read("queue/rejected/" .. other) == "rejected=inventory_unknown\n")
    c.inventory.capacities["2"] = 24
    assert(c:expect("skill", 2).skill_id == 3001005)
    assert(c:read("targets.json"):find(id) and not c:read("queue/move-results/" .. id))
end

-- 贴身跳镖：移动先起跳，越过近战范围后才允许投掷一次。
do
    local c = Client.new()
    c:manage("hunt")
    c.world.facing, c.attack_terrain = "Right", true
    c.character.job, c.character.on_rope = 400, false
    c.character.attack_profile = { family = "swordOL", weapon_id = 1472061, action_set = 7, move_action = 8 }
    c.character.skills = { ["4001344"] = { level = 10, resource = { mpCon = 11, damage = 100, bulletCount = 2 } } }
    c.character.movement = { max_speed = 125, max_jump_height = 77 }
    c.inventory.equipped = { { slot = -11, item_id = 1472061 } }
    c.inventory.items = { { item_id = 2070015, quantity = 4 } }
    c.character.x = 20
    -- 跳镖授权核对的是原角色坐标，不能拿导航的未取整脚点与另一端的显示坐标比较。
    local pose = c.character.physics
    pose.update_id, pose.x, pose.y, pose.on_ground = 1, 20.4, 100, true
    local target = mob(7, 89)
    target.attack_rect = { left = 73, right = 105, top = 48, bottom = 100 }
    c.scene.monsters = { target }
    c:allow("jump", "skill")
    c:start()
    c:advance(500)
    c:command("hunt")
    c:dispatch(c:expect("jump"))
    c.character.on_ground, c.character.physics.velocity.y = false, -350
    pose.on_ground = false
    for _, y in ipairs({ 87, 77 }) do
        c.character.y = y
        pose.update_id, pose.y = pose.update_id + 1, y
        c:advance(40)
        assert(c:count("skill") == 0)
    end
    c.character.y = 62
    pose.update_id, pose.y = pose.update_id + 1, 62
    assert(c:expect("skill", 1, 120).skill_id == 4001344)
    c:advance(120)
    assert(c:count("skill") == 1 and c:count("jump") == 1)
end
