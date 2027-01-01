local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")
local function battle()
    local c = kpq.enter()
    c:allow("skill")
    kpq.page(c, "收集与战士首次转职所需最低等级相同数量的通行证。")
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c.character.x, c.character.y = -160, -346
    -- 队友站在右侧高台，不占底层券的同层优先权。
    c.scene.players[1].x, c.scene.players[1].y = 180, -572
    c.world.facing = "Right"
    c.scene.monsters = {
        {
            object_id = 4,
            template_id = 9300001,
            x = 20,
            y = -357,
            active = true,
            attack_rect = { left = 3, right = 37, top = -385, bottom = -357 },
        },
    }
    return c
end

-- 眼前能隔空打鳄鱼，远处一张券不值得立刻折返。窗口关闭就收券，不等全图清空。
for _, pos in ipairs({ { -335, -346 }, { -700, -218 }, { -500, 107 } }) do
    local c = battle()
    c.scene.drops = { { object_id = 12, item_id = 4001007, x = pos[1], y = pos[2], landed = true } }
    assert(c:expect("skill").skill_id == 2001005)
    assert(c:count("move") == 0 and c:count("jump") == 0 and c:count("pickup") == 0)
    c.scene.monsters[1].active = false
    if pos[2] > 0 then
        assert(c:expect("move").keys[1] == "down")
    else
        assert(c:expect("move").keys[1] == "left")
    end
end

-- 大题量也不能等到怪全没了。一轮接战结束后扫本台，下一只在射程内也不来回切换。
do
    local c = battle()
    c:expect("skill")
    c.scene.drops = { { object_id = 12, item_id = 4001007, x = -300, y = -346, landed = true } }
    c.scene.monsters[1].object_id = 5
    assert(c:expect("move").keys[1] == "left")
    c:advance(300)
    assert(c.held[1] == "left" and c:count("skill") == 1)
    c.character.x = -300
    c:expect("pickup")
end

-- 台 1 走几步才能攻击；缺口还大时，不该为台 3 单张券回绳，又从中绳折返台 1。
do
    local c = battle()
    kpq.stock(c, 3)
    c.character.x, c.character.y = -505, -218
    c.scene.players[1].x, c.scene.players[1].y = 320, 110
    local mob = c.scene.monsters[1]
    mob.x, mob.y = -840, -218
    mob.attack_rect = { left = -857, right = -823, top = -246, bottom = -218 }
    c.scene.drops = { { object_id = 84, item_id = 4001007, x = -11, y = -339, landed = true } }
    assert(c:expect("move").keys[1] == "left" and c:count("jump") == 0)
    c:advance(500)
    assert(c.held[1] == "left" and c:count("jump") == 0)
    kpq.stock(c, 9)
    c:expect("jump")
    assert(c.held[1] == "right")
end

-- 已从中绳选定借道去台 3，途中出现底层券也不跳回去。
do
    local c = battle()
    local a = c.character
    a.x, a.y, a.on_ground, a.on_rope, a.physics = -437, -300, false, true, nil
    assert(c:expect("move").keys[1] == "up")
    c.scene.drops = { { object_id = 12, item_id = 4001007, x = -500, y = 107, landed = true } }
    c:advance(300)
    assert(c.held[1] == "up" and c:count("jump") == 0)
end

-- 已分给自己的落地券足以补齐缺口时，主动收尾。飞行中的券和通行许可证都不能充数。
do
    local c = battle()
    kpq.stock(c, 8)
    local second = { object_id = 14, item_id = 4001007, x = -290, y = -346, landed = false }
    c.scene.drops = {
        { object_id = 12, item_id = 4001007, x = -335, y = -346, landed = true },
        { object_id = 13, item_id = 4001008, x = -160, y = -346, landed = true },
        second,
    }
    assert(c:expect("skill").skill_id == 2001005 and c:count("pickup") == 0)
    second.landed = true
    assert(c:expect("move").keys[1] == "left")
    c.character.x = second.x
    c:expect("pickup")
    c.scene.drops[3] = nil
    kpq.stock(c, 9)
    c.character.x = -335
    c:expect("pickup", 2)
    c.scene.drops = {}
    kpq.stock(c, 10)
    assert(c:expect("party", 2).text == "证书收齐了，我继续帮忙。")
end

-- 同一叠由同台最近的队员取；队友离开后，顺脚能捡就捡，不要求没有怪。
do
    local c = battle()
    local peer = c.scene.players[1]
    peer.x, peer.y = -166, -346
    c.scene.drops = { { object_id = 12, item_id = 4001007, x = peer.x, y = peer.y, landed = true } }
    assert(c:expect("skill").skill_id == 2001005 and c:count("pickup") == 0)
    peer.x = -340
    c:expect("pickup")
    assert(c:count("move") == 0 and c:count("jump") == 0)
end

-- 无动作框的近战仍要核实同台、距离、资源和出手状态，后摇时不折返。
do
    local c = kpq.enter({ condition = "1\t1\n1001004\t1\tmpCon=4\tdamage=108\n" })
    c:allow("skill")
    local a = c.character
    a.on_rope, a.buffs_status, a.buffs = false, "ok", {}
    a.skills = { ["1001004"] = { level = 1, resource = { mpCon = 4, damage = 108 } } }
    c.inventory.equipped = { { slot = -11, item_id = 1302000 } }
    kpq.page(c, "收集与战士首次转职所需最低等级相同数量的通行证。")
    a.x, a.y = -250, -346
    c.world.facing = "Right"
    c.scene.monsters = { { object_id = 8, template_id = 9300001, active = true, x = -210, y = -346 } }
    c.scene.drops = { { object_id = 12, item_id = 4001007, x = -350, y = -346, landed = true } }
    assert(c:expect("skill").skill_id == 1001004)
    a.action_idle = false
    c:advance(250)
    assert(c:count("move") == 0 and c:count("skill") == 1)
    a.action_idle = true
    c.scene.monsters[1].x = -145
    assert(c:expect("move").keys[1] == "left")
end

-- 玩家队长逐关开门。末关合力打慢怪，失活后改选；只拾通行许可证。
do
    local c = kpq.enter()
    c:allow("skill")
    for _, map in ipairs({ 103000801, 103000802, 103000803, 103000804 }) do
        c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
        c:advance(300)
        c.scene.party_events.clear = true
        c:advance(500)
        if map == 103000801 then
            c.character.x, c.character.y = 716, 110
            c:advance(500)
        end
        c:enter(map, map == 103000804 and 0 or 1331, map == 103000804 and -2175 or -121)
    end
    c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
    c.world.facing = "Right"
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c.scene.players = {
        { character_id = 33, name = "队友", x = -180, y = -2175 },
        { character_id = 71, name = "队长", x = 0, y = -2175 },
    }
    local function monster(id, x)
        return {
            object_id = id,
            template_id = 9300002,
            x = x,
            y = -2175,
            active = true,
            hp_source = "server_mob_hp",
            hp_percent = 100,
            hp_sequence = 1,
            attack_rect = { left = x - 14, right = x + 14, top = -2205, bottom = -2175 },
        }
    end
    local slow = monster(13, -170)
    c.scene.monsters = { monster(11, 90), slow }
    c.scene.drops = { { object_id = 22, item_id = 4001007, x = 0, y = -2175, landed = true } }
    local attacks = {
        status = "ok",
        map_id = c.world.map_id,
        scene_generation = c.world.scene_generation,
        first_seq = 1,
        last_seq = 0,
        events = {},
    }
    c.remote_attacks = attacks
    assert(c:expect("skill").skill_id == 2001005)
    for i = 1, 2 do
        c:advance(700)
        assert(#c.held == 0 and c:count("pickup") == 0)
        slow.hp_sequence, slow.hp_percent = i + 1, 100 - i * 5
        attacks.last_seq = i
        attacks.events[i] = { seq = i, character_id = 33, parsed = true, age_ms = 0 }
    end
    assert(c:expect("move", c:count("move") + 1).keys[1] == "left")
    slow.active = false
    -- 同层仍有可攻击目标。未落地的票不抢出手，落地后先捡；票消失就恢复清场。
    c.scene.drops[1].item_id = 4001008
    c.scene.drops[1].landed = false
    c:expect("skill", c:count("skill") + 1)
    assert(c:count("pickup") == 0)
    c.scene.drops[1].landed = true
    c:expect("pickup")
    c.scene.drops = {}
    c:expect("skill", c:count("skill") + 1)
    assert(c:count("pickup") == 1)
end
