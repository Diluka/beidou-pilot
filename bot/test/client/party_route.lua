local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")
local c = kpq.enter()
c:allow("skill")
local function events(clear)
    c.scene.party_events = { clear = clear, wrong = 0, pickups = {} }
    c.scene.players_complete = true
    c.scene.players = {
        { character_id = 33, name = "队友", x = c.character.x, y = c.character.y },
        { character_id = 71, name = "队长", x = c.character.x, y = c.character.y },
    }
end
local function clear_here()
    events(false)
    c:advance(300)
    events(true)
    c:advance(500)
    local session = assert(c:session("lib.kpq.run"))
    assert(
        session.return_reason.map_id == c.world.map_id and session.return_reason.clear,
        "worker must sample clear before map change"
    )
end
-- 此处输入玩家队长开门的观察，不推断按钮或机关成功。
clear_here()
c.character.x, c.character.y = 716, 110
c:advance(500)
c:enter(103000801, 100, 100)
for _, route in ipairs({
    { 103000802, 1331, -121 },
    { 103000803, 1331, -121 },
    { 103000804, -211, -2175 },
}) do
    clear_here()
    c:enter(route[1], route[2], route[3])
end
-- 末关只以本端清怪、落证观察驱动，不以总数或他人状态猜测。
events(false)
c.world.facing = "Right"
c.character.magic_origin_is_caster = true
c.character.job = 200
c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
c.scene.monsters = {
    {
        object_id = 10,
        template_id = 9300002,
        active = true,
        x = -110,
        y = -2175,
        attack_rect = { left = -124, right = -96, top = -2205, bottom = -2175 },
    },
}
assert(c:expect("skill").skill_id == 2001005)
c.scene.monsters = {}
c:advance(800)
c.scene.drops = { { object_id = 21, item_id = 4001008, landed = false, x = -150, y = -2175 } }
c:advance(500)
assert(c:count("pickup") == 0)
c.character.x = -150
-- 画面仍差一像素，实际物理脚点已经踩在落证的楼层。
c.character.y = -2174
c.character.physics.x, c.character.physics.y, c.character.physics.on_ground = -150, -2175, true
c.scene.drops[1].landed = true
c:advance(500)
assert(c:count("pickup") > 0)
c.character.y = -2175
c.character.physics.x, c.character.physics.y, c.character.physics.on_ground = nil, nil, nil
c.scene.drops = {}
c.inventory.items = { { item_id = 4001008, slot = 1, inventory_type = 4, quantity = 3, drop_ref = "passes" } }
c.character.x = -222
c:advance(2600)
-- 逐层输入不同的落点。读数不完整时不能把当前楼层判空。
c.character.x, c.character.y = 163, -1455
c.scene.monsters_complete = false
c:advance(2600)
assert(#c.held == 0)
c.scene.monsters_complete = true
c.character.physics.update_id = 56279
c:advance(4600)
assert(c.held[1] == "right")
c.character.physics.update_id = 56351
c:tick()
assert(#c.held == 0, "实际物理步推进但未移动，应短暂松开方向")
c:advance(300)
assert(c.held[1] == "right")
-- 原版末关：同图门后应直接向左走下平台。物理持续更新却保持零速度，不能一直只写左。
local pose = c.character.physics
c.character.x, c.character.y = 457, -735
pose.x, pose.y, pose.on_ground, pose.support_foothold_id = 457, -735, true, 4
pose.update_id = 24735
c:advance(2150)
assert(c.held[1] == "left", "同一物理帧还不能证明持续停滞")
pose.update_id = 24807
c:advance(60)
assert(#c.held == 0, "直接走落也要在持续停滞时松开方向")
c:advance(250)
assert(c.held[1] == "left")
pose.update_id, pose.x, pose.velocity.x = 24818, 449, -125
c.character.x = 449
c:advance(80)
assert(c.held[1] == "left")
pose.x, pose.y, pose.on_ground, pose.support_foothold_id, pose.velocity.x = nil, nil, nil, nil, 0
c.character.x, c.character.y = 120, -435
c:advance(2600)
c.character.x, c.character.y = 288, -2715
local pass = c:expect("drop_item")
assert(pass.ref == "passes" and pass.count == 3)
c:dispatch(pass)
c.inventory.items = {}
c:advance(1200)
assert(c:session(pass.session_id).return_reason.phase == "wait_clear")
local before = c:count("npc_talk")
c.scene.party_events.clear = true

-- 门已开不等于领到奖。原版给出讲述页、离开奖励地图的确认、内拉回城三次不同对话。
local function answer(n, npc, text, yes)
    local talk = c:expect("npc_talk", before + n)
    assert(talk.npc_id == npc)
    c:dispatch(talk)
    local closed = c.dialog
    c.dialog = {
        dialog_open = true,
        npc_id = npc,
        lines = { text },
        dialog_address = "0xAB",
        buttons = { { control_id = yes and 6 or 1, game_x = 827, game_y = 406, width = 46, height = 18 } },
    }
    local reply = c:expect("npc_reply", n)
    assert(reply.npc_id == npc and reply.action == (yes and "yes" or "next"))
    c:dispatch(reply)
    c.dialog = closed
    c:advance(500)
    assert(c:count("npc_talk") == before + n and c:count("npc_reply") == n)
end
answer(1, 9020001, "这是为了你出色的表现而给予的小奖品。")
c:enter(103000805, 567, 165)
answer(2, 9020002, "你准备好离开这张地图了吗？", true)
c:enter(103000890, -1060, 112)
answer(3, 9020002, "返回城市的路上，请沿着这条路走。")
c:enter(103000000, 10, 100)
c:advance(300)
local ended = c:session(pass.session_id)
assert(ended.status == "completed" and ended.return_reason == "home" and ended.control_released)
assert(#c.held == 0 and c:count("drop_item") == 1)
