local f = dofile(BOT_ROOT .. "/test/lpq_fixture.lua")

-- 仅提供开门特效、实际站位和换图。队员在第三关负责上层，脚边落票先于接战。
local c = f.first(11)
c.scene.party_events.clear = true
f.stand(c, -38, -180)
f.enter(c, 922010200, 94, -2643)
c.scene.party_events.clear = true
f.stand(c, 94, -2643)
f.enter(c, 922010300, -205, -2157, -1563)
c.scene.monsters = { { object_id = 1, template_id = 9300007, active = true, x = -175, y = -2157 } }
c.scene.drops = { { object_id = 2, item_id = 4001022, landed = true, x = -205, y = -2157 } }
assert(c:expect("pickup").session_id == c.worker and c:count("skill") == 0)
c.scene.drops = {}
assert(c:expect("skill").skill_id == 1001004)
c.scene.monsters = {}
c.scene.party_events.clear = true
f.stand(c, -187, -1563, 2)
for i, gate in ipairs({ { 175, -2171 }, { 128, -215 } }) do
    f.enter(c, 922010300 + 100 * i, gate[1], gate[2])
    c.scene.party_events.clear = true
    f.stand(c, gate[1], gate[2])
end
f.enter(c, 922010600, -1, -3162)
f.stand(c, -1, -3162)
c:wait(function() return c.held[1] == "up" end)

-- 主场有怪也有票；只拿本人的票，机关材料留在原地。票消失后重新接战。
f.enter(c, 922010700, -110, -211, -774)
for _, peer in ipairs(c.scene.players) do
    peer.y = -774
end
local trigger = { object_id = 3, item_id = 4001156, landed = true, x = -110, y = -211 }
c.scene.drops = { trigger, { object_id = 4, item_id = 4001022, landed = true, x = -110, y = -211 } }
c.scene.monsters = { { object_id = 5, template_id = 9300010, active = true, x = -80, y = -211 } }
local swings = c:count("skill")
assert(c:expect("pickup", 2).session_id == c.worker and c:count("skill") == swings)
c.scene.drops = { trigger }
assert(c:expect("skill", swings + 1).skill_id == 1001004)
c.scene.drops, c.scene.monsters = {}, {}
c.scene.party_events.clear = true
f.stand(c, 179, -774, 2)
f.enter(c, 922010800, 159, -204)
c.scene.party_events.clear = true
f.stand(c, 159, -204, 257)
f.enter(c, 922010900, 680, 184)
c.scene.party_events.clear = true
f.stand(c, 680, 184)

-- 限时房有箱又有掉落。观察不全不拾取，恢复后优先捡；等待过的箱子须重新看终态。
c:allow("attack")
f.enter(c, 922011000, 214, 489)
local box = { object_id = 6, template_id = 2202004, x = 224, y = 489, state = 2 }
c.scene.party_events.reactors = { box }
c.scene.drops = { { object_id = 7, item_id = 2000004, landed = true, x = 214, y = 489 } }
c.scene.drops_complete = false
assert(c:expect("attack").session_id == c.worker and c:count("pickup") == 2)
c.scene.drops_complete = true
assert(c:expect("pickup", 3).session_id == c.worker)
local attacks = c:count("attack")
c:advance(200)
assert(c:count("attack") == attacks and c:count("pickup") == 3)
box.state, c.scene.drops = 4, {}
c:advance(500)
assert(c:count("attack") == attacks and #c.held == 0)
c.scene.party_events.reactors = { { object_id = 8, template_id = 2202004, x = 224, y = 489, state = 0 } }
assert(c:expect("attack", attacks + 1).session_id == c.worker)
f.enter(c, 922011100, 190, -1133)
f.stand(c, 190, -1133)
f.talk(c, 2040035)
assert(c:count("attack") == attacks + 1 and c:count("pickup") == 3)
