local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local function mob(id, x, y, template)
    return {
        object_id = id,
        template_id = template or 100100,
        x = x,
        y = y,
        active = true,
        can_fly = false,
        attack_rect = { left = x - 10, right = x + 10, top = y - 48, bottom = y },
    }
end

local function platform(i, l, r, y)
    return { index = i, left = l, right = r, open_left = true, open_right = true, segments = { l, r, y, y } }
end

local function shooter(claw, x, y)
    local c = Client.new()
    c:manage("hunt") -- 不开统计，不需要队友、地图热力或站位配置。
    local id, weapon, ammo = claw and 4001344 or 3001005, claw and 1472032 or 1452051, claw and 2070000 or 2060000
    c.character.job, c.character.on_rope = claw and 410 or 300, false
    c.character.x, c.character.y = x, y
    c.character.movement = { max_speed = 125, max_jump_height = 77 }
    c.character.attack_profile =
        { family = claw and "swordOL" or "bow", weapon_id = weapon, action_set = claw and 7 or 3, move_action = 4 }
    c.character.skills = {
        [tostring(id)] = { level = 10, resource = { mpCon = 12, damage = 100, bulletCount = 2 } },
        [claw and "4000001" or "3000002"] = { level = 8 },
    }
    c.inventory.equipped = { { slot = -11, item_id = weapon } }
    c.inventory.items = { { slot = 1, item_id = ammo, quantity = 500 } }
    c.world.facing, c.attack_terrain = "Right", true
    local nav = c.terrain.navigation
    nav.terrain_left, nav.terrain_right, nav.walls, nav.ropes = x - 900, x + 900, {}, {}
    nav.platforms = { platform(1, x - 900, x + 900, y) }
    for k in pairs(nav.candidates) do
        nav.candidates[k] = {}
    end
    c.local_attacks = {
        status = "ok",
        character_id = c.character.id,
        map_id = c.world.map_id,
        scene_generation = 1,
        first_seq = 1,
        last_seq = 0,
        events = {},
        observed_at_ms = 1700000000000,
    }
    c:allow("skill", "move")
    return c, id
end

local function begin(c, options)
    c:start()
    c:advance(500)
    c:command("hunt", options)
end

local function fire(c, id, damage)
    local ring = c.local_attacks
    ring.last_seq = ring.last_seq + 1
    ring.observed_at_ms = 1700000000000 + c.now
    ring.events[ring.last_seq] = {
        seq = ring.last_seq,
        at_ms = ring.observed_at_ms,
        parsed = true,
        skill_id = id,
        x = c.character.x,
        y = c.character.y,
        targets = { { object_id = 1, hits = { damage } } },
    }
end

-- 同一站位、同一受击框，只有相向运动会在三个物理步内进入近端；不依赖热力或分工。
for _, claw in ipairs({ false, true }) do
    for _, speed in ipairs({ 125, 0, -125 }) do
        local c, id = shooter(claw, 0, 100)
        c.character.physics.step_ms = 30
        c.scene.projectiles, c.scene.projectiles_complete = nil, nil
        local approaching = mob(1, claw and 104 or 56, 100)
        if not claw then
            approaching.attack_rect.left, approaching.attack_rect.right = 40, 72
        end
        approaching.velocity = { x = speed, y = 0, source = "native" }
        c.scene.monsters = { approaching }
        begin(c)
        if speed < 0 then
            assert(c:expect("move").keys[1] == "left" and c:count("skill") == 0)
            assert(c:read("events.jsonl"):find('"tactic":"motion_retreat"'))
            c.character.x = -60
        end
        assert(c:expect("skill").skill_id == id)
        if speed >= 0 then assert(c:count("move") == 0) end
        c:command("stop")
        c:advance(600)
        assert(#c.held == 0)
    end
end

-- 自己向怪物靠近也会封住射线；有反向目标时先转身，到位后仍须重新核实弹道。
do
    local c, id = shooter(false, 0, 100)
    c.character.physics.step_ms = 30
    c.character.party = { status = "joined", id = 73, generation = 1, leader_id = 42, member_ids = { 42, 71 } }
    c.scene.players = { { character_id = 71, x = 100, y = 100 } }
    local front = mob(1, 56, 100)
    front.attack_rect.left, front.attack_rect.right = 40, 72
    front.velocity = { x = 0, y = 0, source = "native" }
    c.scene.monsters = { front, mob(2, -180, 100) }
    begin(c)
    assert(c:expect("skill").skill_id == id)
    c.character.physics.velocity.x = 125
    c:expect("release")
    assert(c:expect("move").keys[1] == "left")
    c.world.facing, c.attack_terrain = "Left", false
    c:advance(150)
    assert(c:count("skill") == 1)
    c.attack_terrain = true
    assert(c:expect("skill", 2).skill_id == id)
    c:wait(function() return c:read("targets.json"):find('"target_id":2') end)
end

-- 无炮台的机动分支：贴身怪的框跨过角色时按实际来侧后退，不跟随当前朝向。
for _, sign in ipairs({ -1, 1 }) do
    local c, id = shooter(false, 0, 100)
    c.local_attacks = nil
    c.character.physics.step_ms = 30
    c.world.facing = sign == 1 and "Left" or "Right"
    local close = mob(1, sign * 5, 100)
    close.velocity = { x = 0, y = 0, source = "native" }
    c.scene.monsters = { close }
    begin(c)
    assert(c:expect("move").keys[1] == (sign == 1 and "left" or "right"))
    assert(c:count("skill") == 0)
    c.character.x = -sign * 95
    c.world.facing = sign == 1 and "Right" or "Left"
    assert(c:expect("skill").skill_id == id)
end

-- 即将分离时先不挥弓。持续收到相同快照也只能短等一次，随后恢复原本的解围。
do
    local c, id = shooter(false, 0, 100)
    c.local_attacks = nil
    c.character.physics.step_ms = 30
    local close = mob(1, 39, 100)
    close.velocity = { x = 125, y = 0, source = "native" }
    c.scene.monsters = { close }
    begin(c)
    c:wait(function() return (c:read("events.jsonl") or ""):find('"tactic":"motion_separate"') end)
    assert(c:count("move") == 0 and c:count("skill") == 0)
    assert(c:expect("skill", 1, 180).skill_id == id)
end

-- 射程外的目标即将回来时不追，也不凭预计位置开火。速度未兑现则恢复追击。
for _, returns in ipairs({ true, false }) do
    local c, id = shooter(false, 0, 100)
    c.local_attacks = nil
    c.character.physics.step_ms = 30
    c.scene.monsters = { mob(1, 150, 100) }
    begin(c)
    assert(c:expect("skill").skill_id == id)
    local low = mob(1, 75, 100)
    low.attack_rect.top = 90
    low.velocity = { x = 0, y = -125, source = "native" }
    c.scene.monsters = { low }
    c:expect("release")
    c:advance(40)
    assert(c:count("move") == 0 and c:count("skill") == 1)
    if returns then
        low.attack_rect.top, low.attack_rect.bottom = 82, 92
        assert(c:expect("skill", 2).skill_id == id and c:count("move") == 0)
    else
        assert(c:expect("move", 1, 300).keys[1] == "left" and c:count("skill") == 1)
    end
end

-- 机动反向出手不续期。即便射线通过，长期没有实际进展也要放弃这只怪。
do
    local c = shooter(false, 0, 100)
    c.local_attacks = nil
    c.character.physics.step_ms = 30
    local close = mob(1, 25, 100)
    close.velocity = { x = 0, y = 0, source = "native" }
    c.scene.monsters = { close, mob(2, -150, 100) }
    begin(c)
    assert(c:expect("move").keys[1] == "left")
    c.world.facing = "Left"
    c:expect("skill")
    c:wait(function() return c:read("targets.json"):find("motion_clear") end)
    c:wait(function() return c:read("events.jsonl"):find('"reason":"attack_stalled"') end, 16500)
end

-- 离开默认窗口的邻层也可射。背后贴身一只怪不抢射击；原方向清空后转身，不追。
for _, claw in ipairs({ false, true }) do
    local x, y = claw and -610 or 835, claw and 320 or -54
    local c, id = shooter(claw, x, y)
    c.terrain.navigation.platforms = { platform(1, x - 900, x + 900, y + 60), platform(2, x - 90, x + 90, y) }
    c.scene.monsters = { mob(1, x + 310, y + 60), mob(2, x - 22, y) }
    begin(c)
    assert(c:expect("skill").skill_id == id)
    fire(c, id, 140)
    c:advance(700)
    assert(c:count("move") == 0 and c:read("events.jsonl"):find('"tactic":"turret"'))
    c.scene.monsters = { mob(3, x - 310, y + 60) }
    assert(c:expect("move").keys[1] == "left")
    c.world.facing = "Left"
    assert(c:expect("skill", 2).skill_id == id)
    fire(c, id, 100)
    c:advance(600)
    c.scene.monsters = { mob(4, x - 700, y + 60) }
    c:expect("release", 2)
    c:advance(650)
    assert(c:read("events.jsonl"):find('"reason":"waiting"') and #c.held == 0)
    c.scene.monsters[2] = mob(5, x - 290, y + 60)
    assert(c:expect("skill", 3, 300).skill_id == id)
    c:command("stop")
    c:advance(900)
    assert(c:session("lib.combat.executor").control_released and #c.held == 0)
end

-- 空间可射不等于弹道通畅，无伤害时不能靠续按或旁人经验长期守点。
for _, blocked in ipairs({ false, true }) do
    local c, id = shooter(false, 230, 120)
    c.scene.monsters = { mob(1, 400, 120) }
    c.attack_terrain = not blocked
    begin(c)
    if not blocked then
        c:expect("skill")
        fire(c, id, 0)
    end
    c.character.experience = 9999
    c:advance(4200)
    if blocked then assert(c:count("skill") == 0) end
    local events = c:read("events.jsonl")
    local reason = blocked and "terrain_blocked" or "no_hits"
    assert(events:find('"reason":"' .. reason .. '"') and not events:find('"reason":"waiting"'), events)
end

-- 只有近端封锁时，向空处小步退，不朝怪物身后找更远的站位。
for _, claw in ipairs({ false, true }) do
    local c, id = shooter(claw, 420, 35)
    c.scene.monsters = { mob(1, 445, 35) }
    begin(c)
    assert(c:expect("move").keys[1] == "left" and c:count("skill") == 0)
    assert(c:read("events.jsonl"):find('"reason":"turret_adjust"'))
    c.character.x = 315
    assert(c:expect("skill").skill_id == id)
    c.scene.monsters_complete = false
    c:expect("release")
    c:advance(700)
    assert(#c.held == 0 and c:count("skill") == 1)
    c.scene.monsters_complete = true
    c:expect("skill", 2)
    c:enter(102000000, 0, 0)
    c:advance(700)
    assert(#c.held == 0 and c:read("targets.json"):find("map_changed"))
end

-- 弓的两个近端只通过一个，尚未碰到挥击框，也应该向空处拉开。
do
    local c = shooter(false, 0, 100)
    c.scene.monsters = { mob(1, 240, 100) }
    begin(c)
    c:expect("skill")
    c.scene.monsters = { mob(2, 50, 100) }
    assert(c:expect("move").keys[1] == "left")
    assert(c:read("events.jsonl"):find('"reason":"turret_adjust"'))
end

-- 多次刚开火就被逼停，另一层一直能打，才离开当前受压平台。测试不写炮位坐标。
do
    local c, id = shooter(false, 0, 100)
    local nav = c.terrain.navigation
    nav.platforms[2] = platform(2, -180, -30, 45)
    nav.candidates.jumpup = { 1, 2, -100, -100, 55 }
    c:allow("jump")
    c.scene.monsters = { mob(1, 180, 100) }
    begin(c)
    c:expect("skill")
    fire(c, id, 120)
    c:advance(1800)
    c.scene.monsters[2] = mob(2, 28, 100)
    c:expect("move")
    assert(not c:read("events.jsonl"):find("turret_escape"))
    c.scene.monsters[2] = nil
    c:expect("skill", 2)
    fire(c, id, 100)
    c:advance(1600)
    c.scene.monsters[2] = mob(3, 32, 100)
    c:advance(700)
    local log = c:read("events.jsonl")
    assert(log:find('"platform":2,.-"reason":"turret_escape"'), log)
end

-- 定向狩猎只认主攻；清场后即使另一侧有无关的怪，也不改打它。缺弹撤单。
do
    local c, id = shooter(false, -500, 200)
    c.scene.monsters = { mob(1, -360, 200), mob(2, -800, 200, 100101) }
    begin(c, { map_id = c.world.map_id, mob_ids = "100100" })
    c:expect("skill")
    fire(c, id, 110)
    c:advance(600)
    table.remove(c.scene.monsters, 1)
    c:expect("release")
    c:advance(1800)
    assert(c:count("skill") == 1 and c:count("move") == 0)
    c.scene.monsters[2] = mob(4, -150, 200)
    c:expect("skill", 2)
    c.inventory.items[1].quantity = 0
    c:expect("release", 2)
    c:advance(800)
    assert(#c.held == 0 and c:read("targets.json"):find("projectile_ammo_unverified"))
end

-- 寻位不锁路。去程出现背向可射的新怪要停下转身；目的地已空时也不能继续走完。
for _, intercept in ipairs({ true, false }) do
    local c, id = shooter(true, 0, 0)
    c.scene.monsters = { mob(1, 620, 0), mob(2, 690, 0) }
    begin(c)
    assert(c:expect("move").keys[1] == "right")
    c:wait(function() return c:read("events.jsonl"):find('"reason":"turret_seek"') end, 3000)
    c:advance(180)
    if intercept then
        c.scene.monsters[3] = mob(3, -320, 0)
        c:wait(function()
            local calls = c.calls.move
            return calls[#calls].keys[1] == "left"
        end, 1100)
        c.world.facing = "Left"
        assert(c:expect("skill", 1, 500).skill_id == id)
    else
        c.scene.monsters = {}
        c:advance(1650)
        assert(#c.held == 0 and c:count("skill") == 0)
    end
end

-- 在同一阵地持续命中，远处每次出现新对象与本地可射方向回补分开对照。
for _, local_wave in ipairs({ true, false }) do
    local c, id = shooter(false, 185, 235)
    c.scene.monsters = { mob(1, 320, 235) }
    begin(c)
    c:expect("skill")
    for i = 1, 7 do
        if i == 2 or i == 5 then c.scene.monsters[2] = mob(i, local_wave and 485 or 860, 235) end
        fire(c, id, 100)
        c:advance(800)
    end
    c.scene.monsters = {}
    c:advance(700)
    local log = c:read("events.jsonl")
    assert(log:find('"reason":"waiting"') and not log:find("turret_seek"))
    assert((log:find('"period":') ~= nil) == local_wave, log)
    c:advance(4100)
    assert(c:read("events.jsonl"):find('"reason":"depleted"') and #c.held == 0)
end

-- 同一侧的近怪跟着后退，短移和寻位都没换来投射，不能永远刷新路线。
do
    local c = shooter(false, 300, 200)
    c.scene.monsters = { mob(1, 325, 200) }
    begin(c)
    c:expect("move")
    for _ = 1, 12 do
        c.character.x = c.character.x - 20
        c.scene.monsters[1] = mob(1, c.character.x + 25, 200)
        c:advance(450)
    end
    local log = c:read("events.jsonl")
    assert(log:find('"reason":"turret_adjust".-"reason":"nearby"'), log)
end

-- 无分区租约也可能有同图队友。两侧等价远群继续交给原队伍错峰，不能自行改派寻位。
do
    local c = shooter(false, 0, 100)
    c.character.party = { status = "joined", id = 73, generation = 1, leader_id = 42, member_ids = { 42, 71 } }
    c.scene.players = { { character_id = 71, x = 0, y = 100 } }
    c.scene.monsters = { mob(1, 620, 100), mob(2, -620, 100) }
    begin(c)
    c:expect("move")
    c:advance(1800)
    local log = c:read("events.jsonl")
    assert(log:find('"reason":"field_selected"') and not log:find("turret_seek"), log)
end
