local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local function field(rope_only)
    local c = Client.new()
    c:write("config.conf", c:read("config.conf"):gsub("manage_refuge=0", "manage_refuge=1"))
    local nav = c.terrain.navigation
    nav.platforms = {
        { index = 1, left = 0, right = 300, segments = { 0, 300, 100, 100 }, open_left = true, open_right = true },
        { index = 2, left = 100, right = 200, segments = { 100, 200, 40, 40 }, open_left = true, open_right = true },
    }
    nav.ropes, nav.walls = {}, {}
    nav.candidates = { walk = {}, step = {}, drop = {}, jumpup = { 1, 2, 150, 150, 60 }, rope = {} }
    c.terrain.monster_spawns = { { x = 20, y = 100 } }
    if rope_only then
        nav.platforms[2].segments, nav.candidates.jumpup = { 100, 200, -60, -60 }, {}
        nav.ropes = { { index = 1, x = 150, y1 = -60, y2 = 100, platforms = { 2, -60, 1, 100 } } }
        c.terrain.monster_spawns[2] = { x = 110, y = -60 }
    end
    return c, nav
end

-- 刷点即使在两波怪之间也不安全。上台后停留，受击落地才重新选点。
do
    local c = field()
    c:start()
    c:advance(4900)
    c:allow("move", "jump")
    assert(c:expect("move").keys[1] == "right")
    c.character.x = 150
    c:dispatch(c:expect("jump"))
    c.character.on_ground, c.character.y = false, 60
    c:advance(120)
    c.character.on_ground, c.character.y = true, 40
    c:advance(2000)
    assert(c:read("events.jsonl"):find('"reason":"safe_platform"'))
    assert(#c.held == 0 and c:count("jump") == 1)
    c.character.x, c.character.y, c.character.on_ground = 20, 100, false
    c:advance(1100)
    assert(#c.held == 0)
    c.character.on_ground = true
    c:wait(function() return c.held[1] == "right" end)
    c.scene.monsters = { { object_id = 99, x = 120, y = 40, active = true } }
    c:advance(1800)
    assert(#c.held == 0 and c:count("jump") == 1)
    assert(c:read("events.jsonl"):find('"reason":"target_unsafe"'))
end

-- 已站稳的高台两次损血，即使中间回血、怪物观察短缺也要换到更高处。
do
    local c, nav = field()
    nav.platforms[3] = {
        index = 3,
        left = 100,
        right = 200,
        segments = { 100, 200, -20, -20 },
        open_left = true,
        open_right = true,
    }
    nav.candidates.jumpup = { 1, 2, 150, 150, 60, 2, 3, 150, 150, 60 }
    c.character.x, c.character.y = 150, 40
    c:start()
    c:advance(5500)
    assert(c:read("events.jsonl"):find('"reason":"safe_platform"'))
    c.character.hp = 580
    c:advance(100)
    c.character.hp, c.scene.monsters_complete = 600, false
    c:advance(1100)
    c.character.hp, c.scene.monsters_complete = 590, true
    c:allow("jump")
    c:expect("jump")
    local log = c:read("events.jsonl")
    assert(log:find('"reason":"repeated_hp_loss"') and log:find('"anchor":3'))
end

-- 两层都有刷点，只能在绳子上停留；松绳后不能沿用原安全结论。
do
    local c = field(true)
    c.character.x, c.character.y, c.character.on_ground, c.character.on_rope = 150, -20, false, true
    c:allow("move")
    c:start()
    assert(c:expect("move", 1, 6000).keys[1] == "down")
    c.character.y = 20
    c:advance(1200)
    assert(#c.held == 0 and c:read("events.jsonl"):find('"reason":"safe_rope"'))
    c.character.on_rope = false
    c:advance(1200)
    assert(c:read("events.jsonl"):find('"reason":"waiting_landing"'))
end

-- 宠物准备需要安全地面，不能拿绳上避险点交接。
do
    local c = field(true)
    c.inventory.items = { { inventory_type = 5, slot = 1, item_id = 5000001 } }
    c:start(true)
    c:advance(2000)
    assert(c:read("events.jsonl"):find('"reason":"no_refuge"'))
    assert(not c:read("agent-operation.request"))
end
