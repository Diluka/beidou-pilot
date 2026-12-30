local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")

-- 题量来自 NPC 实际页序，数量来自本人的背包，不从队友报到、落券数量或估计拾取推算。
for _, pair in ipairs({
    { "战士首次转职所需最低等级", 10 },
    { "战士首次转职所需最低力量（STR）", 35 },
    { "魔法师首次转职所需最低智力（INT）", 20 },
    { "弓箭手首次转职所需最低敏捷（DEX）", 25 },
    { "飞侠首次转职所需最低敏捷（DEX）", 25 },
    { "二次转职所需最低等级", 30 },
    { "魔法师首次转职所需最低等级", 8 },
}) do
    local c = kpq.enter()
    local worker = kpq.page(c, "收集与" .. pair[1] .. "相同数量的通行证。")
    c.character.x, c.character.y = -317, 102
    c.inventory.unavailable = { "items" }
    c:advance(300)
    assert(c:count("party") == 0)
    c.inventory.unavailable = {}
    kpq.stock(c, 3)
    local first = c:expect("party")
    assert(first.text == ("我还差 %d 张证书（3/%d）。"):format(pair[2] - 3, pair[2]), first.text)
    assert(first.source == "coordination")
    local drop = { item_id = 4001007, object_id = 61, x = -317, y = 102, landed = false }
    c.scene.drops = { drop }
    c:advance(120)
    assert(c:count("pickup") == 0)
    drop.landed = true
    assert(c:expect("pickup").session_id == worker)
    c.scene.drops = {}
    kpq.stock(c, pair[2])
    assert(c:expect("party", 2).text == "证书收齐了，我继续帮忙。")
    assert(c:count("drop_item") == 0 and c:count("pickup") == 1)
end

-- 抓绳、横坐标归中与动作锁。未知库存不能继续拾取；悬空时没有地面速度。
local question = "收集与战士首次转职所需最低等级相同数量的通行证。"
do
    local c = kpq.enter()
    kpq.page(c, question)
    local a = c.character
    a.x, a.y, a.action_idle = -438, 121, false
    assert(c:expect("move").keys[1] == "up" and c:count("jump") == 0)
    a.action_idle = true
    local jump = c:expect("jump")
    a.on_ground, a.y = false, 55
    c:tick()
    assert(c.calls.release[#c.calls.release].token == jump.token)
    a.on_rope, a.x, a.y, a.physics = true, -436, 43, nil
    c:advance(300)
    assert(c.held[1] == "up" and c:count("jump") == 1)
    a.x, a.y = -337, -1040
    c:expect("jump", 2)
    assert(c.held[1] == "right")
end

-- 朝向与受击框能确认隔台出手时，不跳进缺口；同台落券优先。
do
    local c = kpq.enter()
    c:allow("skill")
    kpq.page(c, question)
    local a = c.character
    a.job, a.magic_origin_is_caster = 200, true
    a.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    a.x, a.y = -160, -346
    c.world.facing = "Left"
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
    c.scene.monsters_complete = false
    c:advance(200)
    assert(c:count("skill") == 0 and c:count("jump") == 0)
    c.scene.monsters_complete = true
    assert(c:expect("move").keys[1] == "right" and c:count("skill") == 0)
    c.world.facing = "Right"
    assert(c:expect("skill").skill_id == 2001005 and #c.held == 0 and c:count("jump") == 0)
    c.scene.drops = { { object_id = 99, item_id = 4001007, x = -160, y = -346, landed = true } }
    c:expect("pickup")
    c.inventory.checksums_valid = false
    c:advance(300)
    assert(c:session("lib.kpq.run").control_released)
end
