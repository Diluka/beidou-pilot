local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local function mob(id, x)
    return {
        object_id = id,
        template_id = 100100,
        x = x,
        y = 100,
        active = true,
        can_fly = false,
        attack_rect = { left = x - 12, right = x + 12, top = 50, bottom = 100 },
    }
end

local function start(id, visible, mobs)
    local c = Client.new()
    c:manage("hunt", "coordination")
    c.world.facing = "Right"
    c.character.id, c.character.x = id, 0
    c.character.job, c.character.magic_origin_is_caster = 200, true
    c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    c.character.party = { status = "joined", id = 80, generation = 1, member_ids = { 42, 43 } }
    c.character.movement = { max_speed = 125, max_jump_height = 75 }
    c.character.on_rope, c.character.buffs_status, c.character.buffs = false, "ok", {}
    c.scene.players = visible and { { character_id = visible, x = 0, y = 100 } } or {}
    c.scene.monsters = mobs
    local nav = c.terrain.navigation
    nav.terrain_left, nav.terrain_right, nav.walls, nav.ropes = -1600, 1600, {}, {}
    nav.platforms = {
        {
            index = 1,
            left = -1600,
            right = 1600,
            open_left = true,
            open_right = true,
            segments = { -1600, 1600, 100, 100 },
        },
    }
    for key in pairs(nav.candidates) do
        nav.candidates[key] = {}
    end
    c:allow("move", "skill")
    c:start()
    c:advance(500)
    c:command("hunt")
    return c
end

-- 两端同时看到近似等价的两群。选择不能依赖列表顺序、朝向或本端对象号。
local a = start(42, 43, { mob(1, -610), mob(2, 600) })
local first = a:expect("move").keys[1]
assert(first == "left" or first == "right")
a.scene.monsters = { mob(2, 610), mob(1, -600) }
for _ = 1, 6 do
    a.character.x = a.character.x + (first == "left" and -20 or 20)
    a:advance(200)
end
for _, call in ipairs(a.calls.move) do
    assert(call.keys[1] == first, "同档波动不得打断已经选定的路线")
end
local b = start(43, 42, { mob(7, 600), mob(8, -610) })
assert(b:expect("move").keys[1] == (first == "left" and "right" or "left"), "两名同队角色应分头探索")

-- 队号居中的第三人已在远处或另一层，不应占用当前两人的探索位次。
for _, peer in ipairs({ { character_id = 43, x = 900, y = 100 }, { character_id = 43, x = 0, y = 20 } }) do
    local directions = {}
    for _, id in ipairs({ 42, 44 }) do
        local c = start(id, 86 - id, { mob(1, -610), mob(2, 600) })
        c.character.party.member_ids = { 42, 43, 44 }
        c.scene.players[2] = peer
        if peer.y == 20 then
            c.terrain.navigation.platforms[2] = {
                index = 2,
                left = -100,
                right = 100,
                open_left = true,
                open_right = true,
                segments = { -100, 100, 20, 20 },
            }
        end
        directions[id] = c:expect("move").keys[1]
    end
    assert(directions[42] ~= directions[44], "远处或异台队友不能占用同一起点的探索名额")
end

for _, id in ipairs({ 42, 43 }) do
    local absent = start(id, nil, { mob(1, -610), mob(2, 600) })
    assert(absent:expect("move").keys[1] == "right", "队友不在场时保持本地最优")
    local other = start(id, 44, { mob(1, -610), mob(2, 600) })
    assert(other:expect("move").keys[1] == "right", "同屏路人不能触发分散")
    local clear = start(id, 85 - id, { mob(1, -950), mob(2, 600) })
    assert(clear:expect("move").keys[1] == "right", "不可为了分散而明显绕远")
    local near = start(id, 85 - id, { mob(1, -600), mob(2, 89) })
    near:expect("skill")
    assert(near:count("move") == 0, "能原地接战时先出手")

    -- 真人队友未发布机器人意向。可见的两次出手、连续小幅掉血和足够的剩余接战时间应使两端同选慢怪。
    local target = mob(1, -610)
    target.hp_source, target.hp_percent, target.hp_sequence = "server_mob_hp", 100, 1
    local assist = start(id, 85 - id, { target, mob(2, 600) })
    assist.scene.players[1].x = -560
    assist.remote_attacks = {
        status = "ok",
        map_id = assist.world.map_id,
        scene_generation = 1,
        first_seq = 1,
        last_seq = 0,
        events = {},
    }
    for i = 1, 2 do
        assist:advance(350)
        target.hp_percent, target.hp_sequence = 100 - 5 * i, i + 1
        assist.remote_attacks.last_seq = i
        assist.remote_attacks.events[i] = { seq = i, parsed = true, age_ms = 0, character_id = 85 - id }
    end
    assert(assist:expect("move").keys[1] == "left", "同档支援机会优先于错开探索")
end
