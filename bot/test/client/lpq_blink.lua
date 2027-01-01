local f = dofile(BOT_ROOT .. "/test/lpq_fixture.lua")
local c = f.lobby(11)
c.character.job = 220
c.character.skills = { ["2201002"] = { level = 20, resource = { mpCon = 13, range = 150 } } }
c.inventory.equipped = { { slot = -11, item_id = 1382001 } }
f.enter(c, 922010100, -38, -180)
f.sent(c, "时空裂缝首关报到，我是瞬移法师。")
for i, role in ipairs({ "物理攻击", "隐身投手", "远程弓手", "物理攻击" }) do
    f.say(c, 11 + i, "时空裂缝首关报到，我是" .. role .. "。")
end

-- 只给队员提供队长开门后的现场和下一张图，不伪造房间分配或脚本进度。
for i, gate in ipairs({ { -38, -180 }, { 94, -2643 }, { -187, -1563 }, { 175, -2171 } }) do
    if i > 1 then f.enter(c, 922010000 + 100 * i, gate[1], gate[2]) end
    c.scene.party_events.clear = true
    f.stand(c, gate[1], gate[2])
    c:wait(function() return c.held[1] == "up" end, 4000)
end
f.enter(c, 922010500, -145, -1291)
f.stand(c, -145, -1291)
c:wait(function() return c.held[1] == "up" end, 2000)

-- 第二张票入包后需连续两次下行。第一段的实际落点晚于受理，冷却必须从落地起算。
f.enter(c, 922010501, -88, -2350, -2241, -2132)
c.scene.players = {}
f.tickets(c, 2)
f.stand(c, -88, -2350)
local first = c:expect("skill")
assert(first.skill_id == 2201002)
c:dispatch(first)
c:advance(360)
f.stand(c, -88, -2241, 2)
c:advance(220)
assert(c:count("skill") == 1 and #c.held == 0)
f.stand(c, -88, -2241, 2)
local second = c:expect("skill", 2)
assert(second.skill_id == 2201002 and second.session_id == first.session_id)
c:dispatch(second)
f.stand(c, -88, -2132, 3)
assert(c:count("skill") == 2)
