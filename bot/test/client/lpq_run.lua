local f = dofile(BOT_ROOT .. "/test/lpq_fixture.lua")
local function gather(c, level, stacks)
    for id, count in pairs(stacks) do
        f.say(c, id, ("时空裂缝第%d关，我已到集合点，带了%d张票。"):format(level, count))
    end
end

local function up(c)
    c:wait(function() return c.held[1] == "up" end, 4000)
end

-- 分别核对地面物件、队长拾取、队员确认和本人入包；不能只凭队聊交证。
local function receive(c, level, id, object, count, total)
    local prefix = ("时空裂缝第%d关，"):format(level)
    f.sent(c, prefix .. "玩家" .. id .. "，请交票。")
    local next_pick = c:count("pickup") + 1
    c.scene.drops = { { object_id = object, item_id = 4001022, landed = true, x = c.character.x, y = c.character.y } }
    c:advance(200)
    assert(c:count("pickup") < next_pick)
    f.say(c, id, prefix .. "票已落地，请捡第" .. object .. "号物品。")
    assert(c:expect("pickup", next_pick).session_id == c.worker)
    c.scene.drops = {}
    table.insert(c.scene.party_events.pickups, { seq = object, object_id = object, character_id = 15, pet = false })
    f.say(c, id, prefix .. "队长已捡走我的" .. count .. "张票。")
    c:advance(300)
    assert(c:count("npc_talk") == c.talks)
    f.tickets(c, total)
end

-- 在大厅回过准备消息也可反悔。原队正常换入首关不能当作一次新的授权。
do
    local member = f.signup(11)
    local stop = member:command("stop")
    member:advance(500)
    assert(member:read("queue/done/" .. stop) == "ok\n")
    f.enter(member, 922010100, -120, -180)
    member:advance(1000)
    assert(not member:session("lib.lpq.run") and member:count("party") == 1 and #member.held == 0)
end

-- 负责最上层的人经过下层时，先从本层击退能打到的老鼠，不必追去其他分区。
do
    local member = f.first(11)
    member.character.job, member.character.magic_origin_is_caster = 220, true
    member.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    member.inventory.equipped = { { slot = -11, item_id = 1382001 } }
    member.scene.monsters = {
        {
            object_id = 160,
            template_id = 9300006,
            active = true,
            x = -65,
            y = -213,
            attack_rect = { left = -78, right = -53, top = -243, bottom = -213 },
        },
    }
    -- 上层已有落票，不能使清路失效；底层并没有通往目标层的直达路。
    member.scene.drops = { { object_id = 161, item_id = 4001022, landed = true, x = -134, y = -2996 } }
    assert(member:expect("skill").skill_id == 2001005)
    assert(member:count("jump") == 0)
end

-- 最左立面不能可靠承接掉落。只等本段目标走回内侧，不因暂时不能出手就判清空。
do
    local leader = f.first(15)
    local mob = { object_id = 161, template_id = 9300006, active = true, x = -265, y = -180 }
    leader.scene.monsters = { mob }
    f.stand(leader, -270, -180)
    assert(leader:count("skill") == 0)
    mob.x = -220
    assert(leader:expect("skill").skill_id == 1001004)
end

-- 亲自报名的队长在首关停手，此后手动七进八也不应借单关入口重启。
do
    local leader = f.first(15)
    local stop = leader:command("stop")
    leader:advance(500)
    assert(leader:read("queue/done/" .. stop) == "ok\n" and leader:session(leader.worker).control_released)
    local sent = leader:count("party")
    f.enter(leader, 922010700, 70, -774)
    leader:advance(500)
    f.enter(leader, 922010800, -190, 454)
    f.stand(leader, -190, 454, 191)
    leader:advance(1000)
    assert(not leader:session("lib.lpq.run") and #leader.held == 0)
    assert(leader:count("party") == sent and leader:count("npc_talk") == 1)
end

-- 被其他队伍占用时关闭拒绝页，不能反复报名。
do
    local leader = f.signup(15)
    f.page(leader, 2040034, "另一个队伍已经进入了该频道的组队任务。")
    leader:advance(1500)
    leader:expect_failure(leader.worker, "signup_rejected")
    assert(leader:count("npc_talk") == 1 and leader:count("npc_reply") == 1 and #leader.held == 0)
end

-- 活动提前结束时只走退场 NPC，回大厅也不能报领奖成功。
do
    local member = f.first(11)
    f.enter(member, 922010000, 88, -187)
    f.page(member, 2040047, "返回招募地图的方法是沿着这条路走。")
    f.enter(member, 221024500, 189, 1670)
    member:advance(1000)
    member:expect_failure(member.worker, "lpq_left_early")
    assert(member:count("npc_talk") == 1 and member:session(member.worker).control_released)
    assert(member:read("state.json"):find('"phase":"stopped"', 1, true))
end

-- 队员只响应队长点名。已派发的交接不因停手、重新授权、错误拾取而重发。
for _, mode in ipairs({ "wrong", "revoke", "stop", "reject", "success" }) do
    local member = f.first(11, mode == "success")
    f.tickets(member, 4)
    local prefix = "时空裂缝第1关，"
    f.say(member, 15, prefix .. "我有21张票。")
    f.stand(member, -120, -180)
    gather(member, 1, { [12] = 0, [13] = 0, [14] = 0, [15] = 21 })
    f.sent(member, prefix .. "我已到集合点，带了4张票。")
    f.say(member, 13, prefix .. "玩家11，请交票。")
    member:advance(600)
    assert(member:count("drop_item") == 0)
    f.say(member, 15, prefix .. "玩家11，请交票。")
    local drop = member:expect("drop_item")
    assert(drop.count == 4 and drop.ref == "stack" and drop.session_id == member.worker)
    if mode == "reject" then
        member:reject(drop, "drop_item_restricted_or_unknown")
        member:advance(500)
        member:expect_failure(member.worker, "drop_item_restricted_or_unknown")
    else
        member:dispatch(drop)
        member.inventory.items = {}
        member.scene.drops = { { object_id = 91, item_id = 4001022, landed = true, x = -120, y = -180 } }
        f.sent(member, prefix .. "票已落地，请捡第91号物品。")
        if mode == "revoke" or mode == "stop" then
            local saved = member:read("management.state")
            if mode == "stop" then
                member:command("stop")
            else
                member:manage("party", "coordination", "chat", "travel", "lpq", "hunt")
            end
            member:advance(600)
            member:write("management.state", saved)
        else
            member.scene.drops = {}
            member.scene.party_events.pickups =
                { { seq = 1, object_id = 91, character_id = mode == "wrong" and 13 or 15, pet = false } }
            member:advance(600)
            if mode == "wrong" then member:expect_failure(member.worker, "handoff_wrong_picker") end
        end
    end
    member:advance(1000)
    if mode == "success" then
        f.sent(member, prefix .. "队长已捡走我的4张票。")
        member.scene.party_events.clear = true
        f.stand(member, -38, -180)
        assert(#member.held == 0)
        up(member)
        -- 方向槽受理却未切图。缺物理更新、离开原位都不补按；原位恢复后等新按键边沿。
        member:advance(2200)
        assert(#member.held == 0)
        f.pose(member, -39, -180)
        member:advance(60)
        assert(#member.held == 0)
        f.pose(member, -38, -180)
        up(member)
        member:advance(200)
        assert(#member.held == 0)
        member:advance(4000)
        member:expect_failure(member.worker, "gate_not_confirmed")
    else
        assert(
            not member:session("lib.lpq.run") and member:session(member.worker).control_released and #member.held == 0
        )
    end
    assert(member:count("drop_item") == 1 and member:count("npc_talk") == 0 and member:count("pickup") == 0)
end

-- 同一个执行会话，关卡之间不重新委派。收集过程以背包与队友报告为输入。
local c = f.first(15)
f.tickets(c, 21)
f.say(c, 11, "时空裂缝第1关，我有4张票。")
f.stand(c, -120, -180)
gather(c, 1, { [11] = 4, [12] = 0, [13] = 0, [14] = 0 })
receive(c, 1, 11, 91, 4, 25)

local function clear(level, npc, target, exit, y)
    f.page(c, npc, "嗨。欢迎来到 玩具塔副本阶段" .. level .. "。")
    f.page(c, npc, "干得好！你已经收集了所有" .. target .. "个通行证。")
    c.inventory.items = {}
    c:advance(400)
    assert(c:session(c.worker).return_reason.phase == "wait_clear")
    c.scene.party_events.clear = true
    c:advance(400)
    assert(c:session(c.worker).return_reason.phase == "gate" and #c.held == 0)
    c.scene.players = {}
    c:advance(2200)
    f.stand(c, exit, y)
    up(c)
end
clear(1, 2040036, 25, -38, -180)

-- 二关陷阱换入副图；四张副图票和主图十一张合并，必须先返回主图再交接。
f.enter(c, 922010200, 175, -2643)
c:advance(300)
assert(c:session(c.worker).return_reason.phase == "trigger_trap")
f.enter(c, 922010201, -157, -3887, -3113)
c.scene.players = {}
f.tickets(c, 4)
f.say(c, 11, "时空裂缝第2关，我有11张票。")
f.stand(c, -157, -3887)
up(c)
f.enter(c, 922010200, 175, -2643)
f.stand(c, 175, -2643)
gather(c, 2, { [11] = 11, [12] = 0, [13] = 0, [14] = 0 })
receive(c, 2, 11, 92, 11, 15)
clear(2, 2040037, 15, 94, -2643)

-- 三关拾取最后一张前，不允许提交。怪物消失、掉落和入包分别到达。
local function kill(template, item, x, y, total)
    local skill, pick = c:count("skill") + 1, c:count("pickup") + 1
    c.scene.monsters = { { template_id = template, object_id = 31, x = x + 30, y = y, active = true } }
    assert(c:expect("skill", skill).skill_id == 1001004)
    c.scene.monsters = {}
    c.scene.drops = { { object_id = 32, item_id = item, x = x, y = y, landed = true } }
    assert(c:expect("pickup", pick).session_id == c.worker)
    c.scene.drops = {}
    c.scene.party_events.pickups = { { seq = 1, character_id = 15, object_id = 32, pet = false } }
    assert(c:count("npc_talk") == c.talks)
    f.tickets(c, total, item)
end

f.enter(c, 922010300, 0, -160, -1563)
f.tickets(c, 31)
kill(9300007, 4001022, 0, -160, 32)
local empty = { [11] = 0, [12] = 0, [13] = 0, [14] = 0 }
f.stand(c, -90, -1563)
gather(c, 3, empty)
clear(3, 2040038, 32, -187, -1563)

-- 暗室由物理和魔法各收三张。队长要按名册逐人核验，不能先提交第一叠。
f.enter(c, 922010400, 60, -2171)
gather(c, 4, { [11] = 3, [12] = 3, [13] = 0, [14] = 0 })
f.stand(c, 60, -2171)
receive(c, 4, 11, 93, 3, 3)
receive(c, 4, 12, 94, 3, 6)
clear(4, 2040039, 6, 175, -2171)

-- 普攻击破最后一段后，等待本箱实物落地并拾取。
local function box(object, template, x, y, item)
    local attack, pickup = c:count("attack") + 1, c:count("pickup") + 1
    f.pose(c, x - 10, y)
    local crate = { object_id = object, template_id = template, x = x, y = y, state = 3 }
    c.scene.party_events.reactors = { crate }
    assert(c:expect("attack", attack).session_id == c.worker)
    crate.state = 4
    c.scene.drops = { { object_id = object + 100, item_id = item, x = x, y = y, landed = true } }
    assert(c:expect("pickup", pickup).session_id == c.worker)
    c.scene.drops = {}
end

-- 五人名册中法师、飞侠各有专房，队长去第四间；只凭背包增量离开副图。
f.enter(c, 922010500, 213, -855)
f.stand(c, 213, -855)
up(c)
c:allow("attack")
f.enter(c, 922010504, 138, -1299, -1493, -2014, -3009, -3535)
c.scene.players = {}
local crates = { { 148, -1299 }, { -216, -1493 }, { 227, -2014 }, { 215, -3009 } }
for i, point in ipairs(crates) do
    box(40 + i, 2202003, point[1], point[2], 4001022)
    f.tickets(c, i)
end
f.stand(c, -147, -3535)
up(c)
f.enter(c, 922010500, 58, -215)
gather(c, 5, { [11] = 8, [12] = 4, [13] = 4, [14] = 4 })
f.stand(c, 58, -215)
receive(c, 5, 11, 95, 8, 12)
receive(c, 5, 12, 96, 4, 16)
receive(c, 5, 13, 97, 4, 20)
receive(c, 5, 14, 98, 4, 24)
clear(5, 2040040, 24, 128, -215)

-- 数字门 331221112132113。每排落左箱，同图传送不换场景；最后一次单独过门。
local rows = {
    { 48, -554, 232 },
    { -225, -723, -49 },
    { 61, -913 },
    { -232, -1090, -142 },
    { 49, -1267, 144 },
    { -222, -1437 },
    { 45, -1601 },
    { -235, -1769 },
    { 52, -1934, 138 },
    { -224, -2127 },
    { 49, -2304, 231 },
    { -232, -2476, -145 },
    { 50, -2657 },
    { -231, -2822 },
    { 50, -2992, 234 },
}
f.enter(c, 922010600, 48, -554)
for i, row in ipairs(rows) do
    f.stand(c, row[1], row[2])
    assert(#c.held == 0 or c.held[1] == "right")
    if row[3] then
        c:wait(function() return c.held[1] == "right" end)
        f.stand(c, row[3], row[2])
    end
    up(c)
    assert(c:session(c.worker).return_reason.phase == "numbers_" .. i)
end
f.stand(c, -1, -3162)
assert(c:session(c.worker).return_reason.phase == "numbers_queue" and #c.held == 0)
c.scene.players = {}
up(c)

-- 机关材料不能当成通行证，清掉最后一只战甲吹泡泡鱼后再拾取。
f.enter(c, 922010700, -110, -211, -774)
f.tickets(c, 2)
for _, peer in ipairs(c.scene.players) do
    peer.y = -774
end
c.scene.drops = { { object_id = 33, item_id = 4001156, x = -110, y = -211, landed = true } }
local pickups = c:count("pickup")
c:advance(400)
assert(c:count("pickup") == pickups)
kill(9300010, 4001022, -110, -211, 3)
f.stand(c, 70, -774)
gather(c, 7, empty)
clear(7, 2040042, 3, 179, -774)

-- 蓝气球第二次交谈只有特效；五人队长也必须亲自占箱，队友均离场后爬梯过门。
f.enter(c, 922010800, 159, -204)
local boxes = { { -217, -223 }, { -150, -223 }, { -217, -184 }, { -150, -184 } }
for i, peer in ipairs(c.scene.players) do
    peer.x, peer.y = table.unpack(boxes[i])
end
f.stand(c, 159, -204, 257)
f.page(
    c,
    2040043,
    "嗨。欢迎来到 玩具塔副本阶段8。在这个阶段，让你的队伍中的5名成员站在那些箱子上。"
)
f.stand(c, -13, -145, 215)
f.talk(c, 2040043)
assert(c:session(c.worker).return_reason.spot == 9)
c.scene.party_events.clear = true
c:advance(500)
assert(#c.held == 0 and c:session(c.worker).return_reason.phase == "gate")
c.scene.players = {}
c:advance(2200)
local jump = c:count("jump") + 1
f.pose(c, 49, -138, 217)
c:advance(100)
f.pose(c, 49, -138, 217)
up(c)
c:expect("jump", jump)
c.character.on_ground, c.character.on_rope = false, true
c:advance(300)
f.stand(c, -120, -391, 197)
up(c)

-- 第九关改认次元钥匙，不能拾取机关的普通票。交证只有特效和换图。
f.enter(c, 922010900, 680, 184, 74, 0)
local floors = c.terrain.navigation.platforms
floors[2].left, floors[2].right, floors[2].segments = 180, 262, { 180, 262, 74, 74 }
floors[3].left, floors[3].right, floors[3].segments = 554, 636, { 554, 636, 0, 0 }
for _, peer in ipairs(c.scene.players) do
    peer.x, peer.y = 222, 74
end
c.scene.drops = { { object_id = 34, item_id = 4001022, x = 680, y = 184, landed = true } }
pickups = c:count("pickup")
c:advance(400)
assert(c:count("pickup") == pickups)
-- 首领跳起时，空中受击框只与孤台的攻击范围相交。不能因此投奔孤台或退出，落地后仍能打。
c.scene.monsters = {
    {
        template_id = 9300012,
        object_id = 31,
        x = 600,
        y = 0,
        active = true,
        attack_rect = { left = 581, right = 619, top = -60, bottom = 0 },
    },
}
f.stand(c, 680, 184)
assert(c:session(c.worker).return_reason.phase == "boss_fight" and #c.held == 0)
kill(9300012, 4001023, 680, 184, 1)
-- 背包已满额，仍要清掉踏板上的召唤怪；不再捡票、击鼠或提前与气球对话。
local swings = c:count("skill")
c.scene.monsters = { { template_id = 9300016, object_id = 41, x = 710, y = 184, active = true } }
assert(c:expect("skill", swings + 1).skill_id == 1001004)
assert(c:count("pickup") == pickups + 1 and c:count("npc_talk") == c.talks)
c.scene.monsters = {}
f.stand(c, 222, 74)
gather(c, 9, empty)
f.page(
    c,
    2040044,
    "嗨。欢迎来到玩具塔副本BOSS阶段。在那个平台上杀死老鼠，揭示出阿利莎尔，并打败他！"
)
f.talk(c, 2040044)
c.inventory.items = {}
c.scene.party_events.clear = true
c:advance(400)
assert(c:session(c.worker).return_reason.phase == "wait_bonus")
local closed = c.dialog
c.dialog = { dialog_open = true, dialog_address = "0x121", npc_id = 2040047 }
c:advance(1100)
local waiting = c:session(c.worker).return_reason
assert(waiting.phase == "wait_bonus" and not waiting.blocked_dialog)
c.dialog = closed
f.enter(c, 922011000, 214, 489)
box(51, 2202004, 224, 489, 2000004)
c.inventory.items = { { inventory_type = 2, slot = 4, item_id = 2000004, quantity = 1 } }
c:advance(500)
assert(c:session(c.worker).return_reason.phase == "bonus")
f.enter(c, 922011100, 190, -1133)
f.stand(c, 190, -1133)
f.page(c, 2040035, "拿去吧，这是你的奖品。")
f.enter(c, 221024500, 189, 1670)
c:advance(800)
assert(c:session(c.worker).status == "running", "仅回大厅不能证明已领奖")
c.inventory.items[1].quantity = 11
c:advance(1500)
local ended = c:session(c.worker)
assert(ended.return_reason == "lpq_rewarded" and ended.control_released and #c.held == 0)
assert(not c:session("lib.lpq.run") and c:count("npc_talk") == c.talks)

-- 窗口占用时拒绝本次报名；关店后即使队长没换，也不能把旧指令续投给新队。
do
    local leader = f.lobby(15)
    leader.shop.open = true
    local id = leader:command("lpq")
    leader:advance(500)
    assert(leader:read("queue/rejected/" .. id) == "rejected=busy\n")
    leader.character.party.id, leader.character.party.generation = 20, 3
    leader.shop.open = false
    leader:advance(1500)
    assert(not leader:session("lib.lpq.run") and leader:count("party") == 0 and leader:count("npc_talk") == 0)
end
