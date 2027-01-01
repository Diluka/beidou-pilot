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
local function sample(id, x, y, vx, vy, support, display_y, display_x)
    actor.x, actor.y = display_x or x, display_y or y
    actor.on_ground = support ~= nil
    pose.update_id, pose.x, pose.y, pose.on_ground = id, x, y, actor.on_ground
    pose.velocity, pose.support_foothold_id = { x = vx, y = vy }, support
    c:advance(60)
end

-- 贴墙跳请求未见离地：重复同一更新不重发，收到新观察后退出起跳区重新助跑。
c:advance(500)
assert(c:count("jump") == before and #c.held == 0, "仅有速度、缺物理脚点，不能凭显示高度起跳")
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
-- 原版三端试验：底层中桶至中层右桶，按物理更新 15180～15198 的相对步数回放。
sample(24, 927, -130, 0, 0, 114)
sample(25, 927, -130, 0, 0, 114)
c:dispatch(c:expect("jump", before + 1))
assert(c.held[1] == "right")
sample(26, 930, -146.75, 100, -495, nil, -143, 929)
assert(#c.held == 0)
sample(28, 936, -173, 100, -375, nil, -166, 934)
assert(#c.held == 0, "仍差 27px，不应只因起跳已过 95ms 就反向制动")
sample(30, 941.90865, -191.9, 93.97, -255, nil, -190, 941)
assert(c.held[1] == "left")
-- 第 15 步已落在右桶，不能因画面滞后重新往底层右桶走。
sample(40, 960, -182, 0, 0, 113, -183)
sample(42, 960, -182, 0, 0, 113)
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
sample(98, 965, -182, 0, 0, 53)
c:advance(500)
assert(#c.held == 0 and c:count("jump") == before + 2, "前人未过门时留在已站稳的机关，不拥到出口")
-- 若当前已经离开原站位，则继续处理实际落点，不能在途中丢下控制。
sample(100, 1330.4, -75, 0, 0, 10, -75, 1330)
sample(101, 1330.4, -75, 0, 0, 10, -75, 1330)
c:dispatch(c:expect("jump", before + 3))
sample(102, 1330.4, -91.75, 0, -495, nil, -91, 1330)
c:advance(400)
sample(117, 1330, -121, 0, 0, 121, -122)
sample(118, 1330, -121, 0, 0, 121)
c:advance(600)
assert(#c.held == 0 and c:count("jump") == before + 3)
table.remove(c.scene.players, 1)
actor.action_idle = false
c:advance(2150)
assert(#c.held == 0 and c:count("jump") == before + 3, "已落门台但动作仍锁定，不能开始计过门时间")
actor.action_idle = true
c:wait(function() return c.held[1] == "up" end, 3000)
local pressed = c:count("move")
c:advance(500)
assert(#c.held == 0 and c:count("jump") == before + 3)
c:advance(4500)
assert(c:count("move") == pressed + 1 and #c.held == 0, "缺少新物理观察时只松键，不补按")
-- 废都也可能在按上受理后留在原地。看到新物理帧仍站在原门，才可再给一次按键边沿。
local worker = c:session("lib.kpq.run").id
sample(119, 1330, -121, 0, 0, 121)
assert(c.held[1] == "up")
c:advance(1200)
c:expect_failure(worker, "puzzle_gate_not_confirmed")
assert(#c.held == 0 and c:session(worker).control_released, "补按不延长原过门期限")
