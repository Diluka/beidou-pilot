local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")
local c = kpq.enter()
local actor, pose = c.character, c.character.physics

-- 玩家开门，正式会话依次过前三关。
for _, map in ipairs({ 103000801, 103000802, 103000803 }) do
    c.scene.party_events.clear = false
    c:advance(300)
    c.scene.party_events.clear = true
    c:advance(500)
    assert(c:session("lib.kpq.run").return_reason.clear)
    c:enter(map, 957, 465)
end
c.scene.party_events.clear = false
local before = c:count("jump")
local function sample(id, x, y, vx, vy, support, display_y)
    actor.x, actor.y = x, display_y or y
    actor.on_ground = support ~= nil
    pose.update_id, pose.x, pose.y, pose.on_ground = id, x, y, actor.on_ground
    pose.velocity, pose.support_foothold_id = { x = vx, y = vy }, support
    c:advance(60)
end

-- 贴墙跳请求未见离地：重复同一更新不重发，收到新观察后退出起跳区重新助跑。
sample(1, 957, 465, 0, 0, 30)
c:advance(600)
sample(2, 957, 465, 0, 0, 30)
c:dispatch(c:expect("jump", before + 1))
c:advance(600)
assert(c:count("jump") == before + 1)
sample(3, 957, 465, 0, 0, 30)
assert(c.held[1] == "left")
sample(4, 921, 465, -125, 0, 30)
assert(c.held[1] == "right")
sample(5, 934, 465, 125, 0, 30)
c:dispatch(c:expect("jump", before + 2))
sample(6, 938, 449, 125, -495)
sample(7, 986, 405, 125, 0, 31)
before = c:count("jump")

-- 默认底层中桶：编号缺读时，重复发布不能当成站稳；接地和脚点持续可信仍能起跳。
actor.x, actor.y = 923, -75
pose.x, pose.y, pose.support_foothold_id, pose.update_id = 923, -75, nil, 8
pose.velocity = { x = 0, y = 0.01 }
c:advance(600)
pose.update_id = 9
c:advance(500)
assert(c:count("jump") == before)
pose.update_id = 10
c:dispatch(c:expect("jump", before + 1))
sample(12, 923, -91, 0, -495)
c:advance(350)
-- 复现已接地而显示 y 仍偏高的样本。旧逻辑此时会在同一 x 再竖跳。
sample(18, 923, -130, 0, 0, 51, -134)
sample(19, 923, -130, 0, 0, 51, -131)
c:advance(500)
assert(#c.held == 0 and c:count("jump") == before + 1)
before = c:count("jump")

-- 队长换至顶桶，本人改去中层右桶。不能在换支撑、滑行或动作锁未清时起跳。
c.scene.players[2].x, c.scene.players[2].y = 927, -234
sample(20, 923, -130, 0, 0, 51)
c:advance(200)
assert(c:session("lib.kpq.run").return_reason.phase == "position_3")
sample(21, 923, -130, 0, 0, 52)
sample(22, 923, -130, 80, 0, 52)
actor.action_idle = false
sample(23, 923, -130, 0, 0, 52)
actor.action_idle = true
assert(c:count("jump") == before)
sample(24, 923, -130, 0, 0, 52)
sample(25, 923, -130, 0, 0, 52)
c:dispatch(c:expect("jump", before + 1))
assert(c.held[1] == "right")
-- 按 V17 实测积分规则取整：每步 30ms，松向 vx 每步减 0.03，反向每步减 6。
sample(26, 926, -146, 100, -495)
assert(#c.held == 0)
sample(30, 938, -191, 99.88, -255)
assert(#c.held == 0, "仍差 25px，不应只因起跳已过 95ms 就反向制动")
sample(31, 941, -198, 99.85, -195)
assert(c.held[1] == "left")
-- 第 15 步已落在右桶，不能因画面滞后重新往底层右桶走。
sample(40, 961, -182, 45.85, 0, 53, -186)
sample(42, 962, -182, 0, 0, 53, -183)
c:advance(700)
assert(#c.held == 0 and c:count("jump") == before + 1)
before = c:count("jump")

-- 独立故障注入：重新给出下桶起点和受阻短落，不把它当成上面正常弹道的自然结果。
sample(50, 923, -130, 0, 0, 52)
sample(51, 923, -130, 0, 0, 52)
c:dispatch(c:expect("jump", before + 1))
sample(52, 926, -146, 100, -495)
c:advance(450)
sample(70, 940, -130, -30, 0, 52, -132)
assert(#c.held == 0)
sample(71, 931, -130, 0, 0, 52)
c:advance(500)
assert(c.held[1] == "right" and c:count("jump") == before + 1)
sample(80, 935, -130, 0, 0, 52)
c:dispatch(c:expect("jump", before + 2))
sample(82, 941, -160, 100, -435)
assert(c.held[1] == "left", "修正起点后，应按剩余距离提前制动")
sample(95, 965, -182, 22, 0, 53, -186)
sample(97, 965, -182, 0, 0, 53, -183)
c:advance(700)
assert(#c.held == 0 and c:count("jump") == before + 2)

-- 已开门，门台同样有显示延迟。仍须等待前一队员离场，不能用再次跳跃替代按上。
c.scene.party_events.clear = true
sample(100, 1333, -75, 0, 0, 70)
sample(101, 1333, -75, 0, 0, 70)
c:dispatch(c:expect("jump", before + 3))
sample(102, 1333, -91, 0, -495)
c:advance(400)
sample(117, 1333, -121, 0, 0, 71, -123)
sample(118, 1333, -121, 0, 0, 71, -122)
c:advance(600)
assert(#c.held == 0 and c:count("jump") == before + 3)
table.remove(c.scene.players, 1)
c:wait(function() return c.held[1] == "up" end, 3000)
c:advance(500)
assert(#c.held == 0 and c:count("jump") == before + 3)
