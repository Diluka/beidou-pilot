-- 复放末关实测路线的落地样本。用真实对话状态机，替身只记录本端指令和派发回执。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local dialog = require("lib.kpq.dialog")
local input, calls, tx = {}, {}, {}
local p = {
    move = function(v)
        input.dir = v
        return true
    end,
    jump = function(v) input.jump = v ~= false end,
    pickup = function(v) input.pick = v ~= false end,
    skill = function(v)
        input.skill = v
        return true
    end,
    stop = function(scope)
        assert(scope == "owned")
        input, tx = {}, {}
    end,
    status = function() return { slots = { transaction = tx } } end,
}
local function submit(id, action)
    calls[#calls + 1] = { npc = id, action = action }
    tx = { feedback_session_id = 42, dispatched = true }
    return true
end
p.npc_talk, p.npc_reply = submit, submit

local c = {
    on_ground = true,
    on_rope = false,
    action_idle = true,
    physics = { velocity = { x = 0 } },
    level = 30,
    job = 100,
    hp = 649,
    max_hp = 649,
    mp = 48,
    max_mp = 48,
    skills_complete = true,
    buffs_status = "ok",
    buffs = {},
    skills = { ["1001004"] = { level = 20, resource = { mpCon = 12, damage = 260 } } },
}
local scene = { monsters = {}, drops = {}, monsters_complete = true, drops_complete = true }
local closed = {
    dialog_open = false,
    focused_talk_dialog_open = false,
    registered_talk_dialog_open = false,
    script_dialog_open = false,
}
local g = {
    log = function() end,
    character = c,
    player = p,
    scene = scene,
    world = { map_id = 103000804, facing = "Right" },
    dialog = closed,
    inventory = { status = "ok", checksums_valid = true, equipped = { { slot = -11, item_id = 1302008 } } },
}
local ctx = { game = g, tick = { time = 0, script_id = 42 }, state = {} }
local catalog = { skills = { [1001004] = { [20] = { mpCon = 12 } } } }
local final = require("lib.kpq.final")
local prize = require("lib.kpq.prize")
local s, q, stage
local function step(x, y, seconds)
    q.catalog = catalog
    c.x, c.y = x, y
    ctx.tick.time = ctx.tick.time + (seconds or 0.1)
    dialog.attach(ctx, q)
    return stage.step(ctx, s, q)
end
local function at(x, y, dir, seconds, jump)
    local status, reason = step(x, y, seconds)
    assert(not status, reason or status)
    assert(input.dir == dir, ("%d,%d: %s expected %s"):format(x, y, tostring(input.dir), tostring(dir)))
    assert(not not input.jump == not not jump)
end

-- 不用队长、职业或持有数分配战场。玩家捡走整堆、本端没捡到也必须回程。
for _, party in ipairs({
    { members = { 2, 4, 8 }, bot_leader = false, passes = 0 },
    { members = { 2, 4, 8, 9 }, bot_leader = false, passes = 3 },
    { members = { 2, 4, 8 }, bot_leader = true, is_leader = true, passes = 0 },
    { members = { 2, 4, 8, 9 }, bot_leader = true, is_leader = true, passes = 4 },
}) do
    stage, s, q = final, {}, party
    g.world.map_id, c.id, q.leader = 103000804, q.is_leader and 2 or 4, 2
    at(-211, -2715, "right")
    at(241, -2445, "left")
    scene.monsters = { { template_id = 9300002, x = 100, y = -2175 } }
    at(-100, -2175, "right")
    at(65, -2175, nil)
    assert(input.skill == 1001004)
    input.skill, q.hold = 2001002, true
    at(65, -2175, nil)
    assert(input.skill == 2001002)
    q.hold = false
    scene.monsters, scene.drops = {}, { { item_id = 4001008, x = 70, y = -2175, landed = false } }
    at(40, -2175, "right")
    assert(not input.pick and not input.skill)
    at(70, -2175, nil, 3)
    assert(not input.pick)
    scene.drops[1].landed = true
    at(70, -2175, nil)
    assert(input.pick)
    scene.drops, scene.drops_complete = {}, false
    at(-222, -2175, nil, 3)
    assert(not input.pick)
    scene.drops_complete = true
    at(-222, -2175, nil)
    at(-222, -2175, "up", 2.4)
    at(-222, -2175, nil, 0.3)
    at(-225, -1755, "right")
    scene.monsters = { { template_id = 9300000, x = 480, y = -1455 } }
    at(444, -1455, nil)
    assert(input.skill == 1001004)
    scene.monsters = {}
    at(444, -1455, nil)
    at(444, -1455, "up", 2.4)
    at(488, -735, "left")
    scene.monsters = { { template_id = 9300003, x = 162, y = -435 } }
    at(120, -435, nil)
    assert(input.skill == 1001004)
    scene.monsters = {}
    at(120, -435, nil)
    scene.monsters_complete = false
    at(120, -435, nil, 3)
    scene.monsters_complete = true
    at(120, -435, nil)
    at(120, -435, "right", 2.4)
    at(395, -435, "up", 0.2, true)
    c.on_ground, c.on_rope, c.physics = false, true, nil
    at(395, -560, "up")
    c.on_ground, c.on_rope, c.physics = true, false, { velocity = { x = 0 } }
    at(488, -735, "up", 2)
    at(444, -1455, "left")
    at(-28, -1455, "up", 3, true)
    at(-28, -1755, "left", 2)
    at(-96, -1755, "left", 0.6, true)
    at(-225, -1755, "up", 1)
    at(-222, -2175, "right")
    at(475, -2175, "up", 5, true)
    at(475, -2445, "left", 2)
    at(400, -2445, "left", 1, true)
    at(241, -2445, "up", 2, true)
    at(241, -2715, "right", 2)
    assert(step(288, -2715) == "gathered" and not input.dir and not input.pick and not input.skill)
end

-- 实机带两张证去下一层：平地上持续右行却停在 x=163，动作空闲且物理步正常更新。
do
    s, q = { pending = { [3] = true } }, { passes = 2 }
    c.physics.update_id = 56279
    at(163, -1455, "right")
    at(163, -1455, "right", 2.1) -- 不能用同一物理样本判断停滞。
    c.physics.update_id = 56351
    at(163, -1455, nil)
    assert(not input.pick and not input.skill and #calls == 0)
    c.physics.update_id = 56354
    at(163, -1455, nil)
    c.physics.update_id = 56359
    at(163, -1455, "right", 0.15)
    c.physics.update_id = 56429
    at(163, -1455, "right", 2.1) -- 同一段停滞不循环脉冲。
    c.physics.update_id = 56490
    at(354, -1455, "right", 2.1) -- 有进展不松键。
    c.action_idle = false
    at(354, -1455, "right", 2.1)
    c.action_idle, c.physics.update_id = true, 56496
    at(354, -1455, "right")
    c.physics.update_id = 56566
    at(354, -1455, nil, 2.1)
    -- 原地有证出现，重新决策而非无条件重放右键。
    scene.drops = { { item_id = 4001008, x = 354, y = -1455, landed = true } }
    at(354, -1455, nil)
    assert(input.pick and not input.jump and #calls == 0)
    c.physics.update_id, scene.drops = nil, {}
end

-- 提前召回也不能忽略仍在下层的证、活怪；离开视野后继续补查，直到在该层确认清空。
s, q = {}, { returning = true, passes = 0 }
scene.drops = { { item_id = 4001008, x = 145, y = -435, landed = true } }
at(-222, -2175, "up")
scene.drops = {}
at(-225, -1755, "right")
at(444, -1455, "up")
scene.drops = { { item_id = 4001008, x = 145, y = -435, landed = true } }
at(145, -435, nil)
assert(input.pick)
scene.drops = {}
at(145, -435, nil)
at(145, -435, "right", 3)
scene.monsters = { { template_id = 9300000, x = 76, y = -1455 } }
at(288, -2715, "left")
at(75, -1455, nil)
assert(input.skill == 1001004)
scene.monsters = {}
at(75, -1455, nil)
at(75, -1455, "left", 3)
assert(step(288, -2715) == "gathered")

local function enter(map)
    stage, s, q, calls = prize, {}, {}, {}
    g.world.map_id, g.dialog = map, closed
end
local function answer(x, y, npc, body, action)
    at(x, y, nil)
    at(x, y, nil)
    assert(#calls == 1 and calls[1].npc == npc and not calls[1].action)
    g.dialog = { dialog_open = true, dialog_address = "0xAB", npc_id = npc, lines = { body } }
    g.dialog.buttons = { { control_id = action == "yes" and 6 or 1, game_x = 827, game_y = 406, width = 46, height = 18 } }
    at(x, y, nil)
    at(x, y, nil, 0.2)
    at(x, y, nil)
    assert(#calls == 1)
    at(x, y, nil, 0.3)
    assert(#calls == 2 and calls[2].npc == npc and calls[2].action == action)
end
for _, leader in ipairs({ false, true }) do
    enter(103000804)
    q.is_leader = leader
    at(288, -2715, nil)
    assert(#calls == 0)
    q.clear = true
    at(395, -435, "up", 1, true)
    answer(288, -2715, 9020001, "这是为了你出色的表现而给予的小奖品。", "next")
    g.dialog = closed
    at(288, -2715, nil)
    at(288, -2715, nil, 2)
    assert(#calls == 2)
    enter(103000805)
    at(-259, 165, "right")
    answer(567, 165, 9020002, "你准备好离开这张地图了吗？", "yes")
    enter(103000890)
    at(-671, 152, "left")
    at(-1060, 180, nil, 4, true)
    answer(-1060, 112, 9020002, "返回城市的路上，请沿着这条路走。", "next")
end

-- 原版曾在交十证后立即交谈未弹领奖页。冷却后只派发一次，过期不得补点。
enter(103000804)
q.clear, q.is_leader, q.closed = true, true, ctx.tick.time
at(288, -2715, nil, 0.8)
at(288, -2715, nil, 1)
assert(#calls == 0)
at(288, -2715, nil, 0.4)
at(288, -2715, nil)
at(288, -2715, nil)
local timeout, why = step(288, -2715, 9)
assert(timeout == "failed" and why == "npc_page_missing" and #calls == 1)
enter(103000804)
q.clear = true
answer(288, -2715, 9020001, "小奖品", "next")
g.dialog.lines = { "请先在你的背包里腾出空间！" }
at(288, -2715, nil)
local status, reason = step(288, -2715, 0.2)
assert(status == "failed" and reason == "prize_inventory_full" and #calls == 2)
enter(103000805)
answer(567, 165, 9020002, "你准备好离开这张地图了吗？", "yes")
g.dialog = closed
at(567, 165, nil)
status, reason = step(567, 165, 6)
assert(status == "failed" and reason == "prize_warp_unconfirmed" and #calls == 2)
print("KPQ: final sweep, return, recovery, individual prize and exit passed")
