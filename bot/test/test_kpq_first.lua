-- 以首关实跑的 NPC 页序、角色位置和背包反馈驱动真实对话与关卡逻辑。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local dialog = require("lib.kpq.dialog")
local first = require("lib.kpq.first")

local questions = {
    {"收集与战士首次转职所需最低等级相同数量的通行证。", 10},
    {"收集与战士首次转职所需最低力量（STR）相同数量的通行证。", 35},
    {"收集与魔法师首次转职所需最低智力（INT）相同数量的通行证。", 20},
    {"收集与弓箭手首次转职所需最低敏捷（DEX）相同数量的通行证。", 25},
    {"收集与飞侠首次转职所需最低敏捷（DEX）相同数量的通行证。", 25},
    {"收集与二次转职所需最低等级相同数量的通行证。", 30},
    {"收集与魔法师首次转职所需最低等级相同数量的通行证。", 8},
}
local success = "这是正确的答案！为此，你刚刚获得了一个通行证。请将它交给队伍的队长。"
local wrong = "对不起，但那不是正确的答案！" .. questions[1][1]

local function setup(leader)
    local e = {talks = 0, replies = 0, picks = 0, attacks = 0, messages = {}}
    local c = {id = leader and 104 or 96, x = 545, y = 111, on_ground = true, action_idle = true, drop_gate_open = true,
        physics = {velocity = {x = 0}}, hp = 100, max_hp = 100, mp = 100, job = 200, skills_complete = true,
        magic_origin_is_caster = true, skills = {[2001005] = {level = 20, resource = {mpCon = 20, mad = 40}}}}
    local scene = {monsters = {}, drops = {}, monsters_complete = true, drops_complete = true}
    local q = {leader = 104, is_leader = leader or false, members = {96, 104, 108}, crew = {96, 108},
        players = {[c.id] = c}, coupons = 0, passes = 0, ready = {}, gathered = {}, pickups = {}}
    function q.say(text) e.messages[#e.messages + 1] = text end
    local d = {dialog_open = false, focused_talk_dialog_open = false, registered_talk_dialog_open = false}
    d.buttons = {{control_id = 8193, game_x = 827, game_y = 406, width = 46, height = 18}}
    local tx = {}
    local p = {}
    function p.move(dir) e.dir = dir; return true end
    function p.jump(on) e.jump = on ~= false; return true end
    function p.pickup(on)
        e.pick = on ~= false
        if e.pick then e.picks = e.picks + 1 end
        return true
    end
    function p.skill(id)
        e.skill = id
        if id then e.attacks = e.attacks + 1 end
        return true
    end
    function p.attack() e.attacks = e.attacks + 1; return true end
    function p.stop(scope)
        assert(scope == "owned")
        e.dir, e.jump, e.pick, e.skill, e.stopped = nil, false, false, nil, true
        return true
    end
    function p.status() return {slots = {transaction = tx}} end
    e.drops = {}
    function p.drop_item(ref, count)
        assert(not e.pick and not e.skill and not e.dir and math.type(count) == "integer")
        e.drops[#e.drops + 1] = {ref = ref, count = count}
        return true
    end
    function e.dispatched(id)
        tx = {input_action = "drop_item", feedback_session_id = id, session_id = id, dispatched = true}
    end
    function p.npc_talk(id)
        assert(id == 9020001 and not d.dialog_open)
        e.talks = e.talks + 1
        tx = {feedback_session_id = 15, dispatched = true}
        return true
    end
    function p.npc_reply(id, action)
        assert(id == 9020001 and action == "next" and d.dialog_open)
        e.replies = e.replies + 1
        tx = {feedback_session_id = 15, dispatched = true}
        return true
    end
    local game = {player = p, character = c, scene = scene, dialog = d,
        inventory = {status = "ok", checksums_valid = true, unavailable = {}, items = {}}, log = function() end,
        world = {map_id = 103000800, facing = "right"}}
    local ctx = {game = game, tick = {time = 0, script_id = 15}}
    local state, gate = {}, {}
    function e.stock(n, extra)
        q.coupons = n + (extra or 0)
        local items = {{inventory_type = 4, item_id = 4001126, slot = 5, quantity = 27, drop_ref = "unrelated"}}
        if n > 0 then items[2] = {inventory_type = 4, item_id = 4001007, slot = 6, quantity = n, drop_ref = "first"} end
        if extra then items[#items+1] = {inventory_type = 4, item_id = 4001007, slot = 7, quantity = extra, drop_ref = "next"} end
        game.inventory.items = items
    end
    function e.step(dt)
        e.stopped = false
        ctx.tick.time = ctx.tick.time + (dt or 0.2)
        dialog.attach(ctx, q)
        return first.step(ctx, state, q)
    end
    function e.gate(dt)
        ctx.tick.time = ctx.tick.time + dt
        return first.gate(ctx, gate, q)
    end
    function e.page(text, early)
        local n = e.talks + 1
        for _ = 1, 8 do
            assert(not e.step())
            if e.talks == n then break end
        end
        assert(e.talks == n)
        if early then q.coupons, q.passes = 0, 1 end
        -- 事务已派发，窗口和关闭反馈晚到，不补点。
        for _ = 1, 4 do assert(not e.step()) end
        d.dialog_open, d.npc_id, d.lines, d.dialog_address = true, 9020001, {text}, "0xAA"
        for _ = 1, 6 do assert(not e.step()) end
        assert(e.talks == n and e.replies == n)
        d.dialog_open = false
        return e.step()
    end
    function e.floor()
        c.x, c.y = -700, -218
        scene.drops = {{item_id = 4001007, object_id = 61, x = -700, y = -218, landed = true}}
        scene.monsters = {{object_id = 81, template_id = 9300001, x = -650, y = -218, active = true, hp_percent = 100,
            attack_rect = {left = -667, right = -633, top = -246, bottom = -218}}}
    end
    e.c, e.q, e.scene, e.d, e.ctx, e.state = c, q, scene, d, ctx, state
    function e.reject(reason) tx = {feedback_session_id = 15, effect = "rejected", dispatched = false, reason = reason} end
    return e
end

for _, sample in ipairs(questions) do
    local e = setup()
    assert(not e.page(sample[1]))
    e.floor()
    e.q.coupons = sample[2] - 1
    e.scene.drops[1].landed = false
    assert(not e.step() and not e.pick)
    e.scene.drops[1].landed = true
    assert(not e.step() and e.pick and not e.q.collected)
    assert(not e.step() and not e.pick and e.picks == 1)
    e.q.coupons = sample[2]
    assert(not e.step() and e.q.collected and not e.pick and e.attacks == 1)
    assert(not e.step(1) and e.picks == 1 and e.talks == 1)
    e.q.returning = true
    assert(not e.step() and e.dir == "down" and not e.skill)
    e.c.x, e.c.y = 300, 111
    assert(not e.step() and e.dir == "right" and e.talks == 1)
    e.c.x = 545
    assert(not e.page(success, true))
    assert(e.step() == "gathered" and e.talks == 2 and e.replies == 2 and not e.state.dialog)
end

-- 领题后就报数。即使别处一直有券，捡到券也不推迟下一次报告。
local e = setup()
assert(not e.page(questions[1][1]))
e.floor()
e.scene.drops = {{item_id = 4001007, x = 303, y = -681, landed = true}}
e.step()
assert(#e.messages == 1 and e.messages[1] == "我还差 10 张证书（0/10）。")
e.step(30)
e.q.coupons = 4
e.step(149)
assert(#e.messages == 1)
e.q.coupons = 8
local attacks = e.attacks
assert(not e.step(1) and e.attacks > attacks and e.q.phase == "collect")
assert(#e.messages == 2 and e.messages[2] == "我还差 2 张证书（8/10）。")
-- 数量不变也要按时报告，地面读数不参与报数判断。
e.scene.drops_complete = false
e.step(180)
assert(#e.messages == 3 and e.messages[3] == e.messages[2])
e.q.coupons = nil
e.step(180)
assert(#e.messages == 3)
e.q.coupons = 9
e.step(400); e.step()
assert(#e.messages == 4 and e.messages[4] == "我还差 1 张证书（9/10）。")
e.q.coupons = 10
e.step(180); e.step(180)
assert(e.q.collected and e.q.phase == "assist" and #e.messages == 4)

-- 新一局从已持有的数量起报。缺读不猜零，持有量已足就只走原有报满流程。
e = setup()
assert(not e.page(questions[2][1]))
e.q.coupons = nil
e.step()
assert(#e.messages == 0)
e.stock(1, 2)
e.step()
assert(#e.messages == 1 and e.messages[1] == "我还差 32 张证书（3/35）。")
e = setup()
e.stock(8)
assert(not e.page(questions[7][1]))
e.step(); e.step(180)
assert(e.q.collected and #e.messages == 0)

e = setup(true)
e.step(); e.step(180)
assert(#e.messages == 0)
e.floor()
assert(not e.step() and e.attacks == 1 and not e.pick and not e.q.collected)
e.q.hold, e.skill = true, 123
assert(not e.step() and e.skill == 123 and e.attacks == 1)
e.q.hold, e.q.returning = false, true
e.c.x, e.c.y = 545, 111
assert(e.step() == "gathered" and e.talks == 0 and not e.pick)

-- 同一叠券只能分给一个人。队长站在券上也不参加分配，其他缺券队员仍能出手。
for _, y in ipairs({55, 110, -218}) do
    local bots = {}
    local players = {[104] = {x = -590, y = y}}
    for id, x in ipairs({-760, -618, -700}) do
        local a = setup()
        a.c.id, a.q.crew, a.q.players = id, {1, 2, 3}, players
        players[id], bots[id] = a.c, a
        assert(not a.page(questions[1][1]))
        a.floor()
        a.c.x = x
        a.scene.drops = {{item_id = 4001007, object_id = 90, x = -590, y = y, landed = true}}
        local mob = a.scene.monsters[1]
        mob.hp_percent, mob.x, mob.attack_rect.left, mob.attack_rect.right = 5, -550, -567, -533
    end
    for id, a in ipairs(bots) do
        a.q.members, a.q.all = {1, 2, 3, 104}, true
        a.scene.players_complete = false
        a.step()
        assert(a.skill == 2001005)
        a.scene.players_complete = true
        a.step()
        if id == 2 then assert(not a.skill and a.dir == (y > 0 and "down" or "right"))
        else assert(a.skill == 2001005 and not a.jump) end
    end
    -- 负责取券的队友先从别处收齐了，余下两人仍只有一个接手。
    for _, a in ipairs(bots) do a.q.ready[2] = true end
    bots[1].step(); bots[3].step()
    assert(bots[1].skill == 2001005 and not bots[3].skill)
    -- 另一人的宠物把券捡走，不能算作自己的进展，也不再追空券。
    local a = bots[3]
    a.scene.drops, a.q.pickups = {}, {{object_id = 90, pet = true, character_id = 1, seq = 1}}
    a.step()
    assert(a.skill == 2001005 and not a.pick and not a.q.collected)
end

-- 队长在底层扔一整叠，按每个人的实际入包量接力。谁先捡都只保留自己的份额。
local function take(question, held, stack)
    local bot = setup()
    assert(not bot.page(questions[question][1]))
    bot.floor()
    bot.stock(held)
    bot.scene.drops = {{item_id = 4001007, x = 545, y = 96, landed = true}}
    assert(not bot.step() and bot.dir == "down")
    bot.c.x, bot.c.y = -450, 120
    assert(not bot.step() and bot.dir == "right")
    bot.c.x, bot.c.y = 545, 106
    assert(not bot.step() and bot.pick)
    bot.scene.drops = {}
    bot.stock(held + stack)
    assert(not bot.step() and not bot.pick and #bot.drops == 0)
    if held + stack > questions[question][2] then
        assert(not bot.q.collected and bot.dir == "left")
        bot.c.x = 310
        assert(not bot.step() and #bot.drops == 1 and bot.drops[1].ref == "first")
    end
    return bot
end
local function confirm(bot, keep)
    bot.dispatched(15)
    assert(not bot.step() and bot.stopped and not bot.q.collected and #bot.drops == 1)
    bot.stock(keep)
    assert(not bot.step() and not bot.state.sharing)
    bot.scene.drops = {{item_id = 4001007, x = 310, y = 98, landed = true}}
    assert(not bot.step() and bot.q.collected and not bot.pick and #bot.drops == 1)
    return bot.drops[1].count
end
e = take(1, 9, 10)
assert(e.drops[1].count == 9)
e = take(1, 1, confirm(e, 10))
assert(e.q.collected and #e.drops == 0)
local rest = 75
for _, sample in ipairs({{2, 7, 47}, {1, 3, 40}, {4, 12, 27}}) do
    e = take(sample[1], sample[2], rest)
    rest = confirm(e, questions[sample[1]][2])
    assert(rest == sample[3])
end
e = take(1, 2, 5)
assert(not e.q.collected and e.q.phase == "collect" and #e.drops == 0)

-- 玩家站在克鲁特旁，整叠券实际落在高 52 像素的坡上。上跳捡到后走下斜坡再分券。
e = setup()
assert(not e.page(questions[7][1]))
e.stock(5)
e.scene.drops = {{item_id = 4001007, x = 541, y = 55, landed = true}}
e.c.x, e.c.y, e.c.physics.velocity.x = 541, 107, 30
assert(not e.step() and not e.jump and not e.pick and not e.dir)
e.c.physics.velocity.x = 0
assert(not e.step() and e.jump and not e.pick)
assert(not e.step() and not e.jump and not e.pick)
assert(not e.step(0.5) and e.jump and not e.pick)
e.c.on_ground, e.c.y = false, 77
assert(not e.step() and e.pick and not e.jump)
e.stock(16)
assert(not e.step() and not e.pick and #e.drops == 0)
e.c.on_ground, e.c.y = true, 65
assert(not e.step() and e.dir == "right" and #e.drops == 0)
e.c.x, e.c.y = 556, 105
assert(not e.step() and e.dir == "left" and #e.drops == 0)
e.c.x = 307
assert(not e.step() and e.drops[1].count == 8)
assert(confirm(e, 8) == 8)

-- 实机已有 1 张，队长整叠补 36 张。答案 30，一次从大叠退 7，不能连丢 1 和 6。
e = setup()
assert(not e.page(questions[6][1]))
e.c.x, e.c.y = 307, 98
e.stock(1, 36)
assert(not e.step() and #e.drops == 1 and e.drops[1].ref == "next" and e.drops[1].count == 7)
e.dispatched(15); e.stock(1, 29)
assert(not e.step() and e.stopped and not e.q.collected)
assert(not e.step() and e.q.collected and #e.drops == 1)

-- 同局恢复实测：从 3/35 收到 33 张时正挂中绳，脚下没有地面和速度样本。
-- 不应松开全部方向挂在原地，也不能在离绳前宣告已收齐或发起丢物。
e = setup()
assert(not e.page(questions[2][1]))
e.stock(3, 33)
e.c.x, e.c.y, e.c.on_ground, e.c.on_rope, e.c.physics = -437, -353, false, true, nil
e.state.grab = true
assert(not e.step() and e.dir == "right" and e.jump and not e.state.grab)
assert(e.q.phase == "share_coupons" and not e.q.collected and #e.drops == 0)
e.c.on_rope = false
assert(not e.step(.2) and e.dir == "right" and not e.jump and not e.q.collected)
assert(not e.step(.4) and not e.dir and #e.drops == 0)
e.c.on_ground, e.c.physics, e.c.drop_gate_open = true, {velocity = {x = 0}}, false
e.c.x, e.c.y = -286, 101
assert(not e.step(2) and #e.drops == 0)
e.c.drop_gate_open = true
assert(not e.step() and #e.drops == 1 and e.drops[1].count == 1 and e.drops[1].ref == "next")
e.dispatched(15); e.stock(3, 32)
assert(not e.step() and e.stopped and not e.q.collected)
assert(not e.step() and e.q.collected and #e.drops == 1)

-- 跨栈时先确认整栈出包，再按最新槽位丢另一栈的一部分。
e = setup()
assert(not e.page(questions[1][1]))
e.floor(); e.stock(100, 24)
e.c.action_idle = false
assert(not e.step() and not e.pick and #e.drops == 0)
e.c.action_idle = true
assert(not e.step() and e.drops[1].count == 100)
e.dispatched(15); e.stock(0, 24)
assert(not e.step() and e.stopped and not e.q.collected)
assert(not e.step(0.356) and #e.drops == 1 and not e.q.collected)
assert(not e.step(0.7) and e.drops[2].ref == "next" and e.drops[2].count == 14)
e.stock(0, 10); e.dispatched(15)
assert(not e.step() and e.stopped)
assert(not e.step() and e.q.collected and not e.pick and #e.drops == 2)

-- 原版提示阻塞超过 6 秒，不能结束会话或撤销仍在执行的事务。关窗且确认没有调用丢物后，
-- 等待重新允许操作，再按新背包选槽，不复用旧意图。
for _, reason in ipairs({"drop_gate_interrupted", "drop_native_gate_closed"}) do
    e = take(4, 24, 2)
    local tx = e.ctx.game.player.status().slots.transaction
    tx.input_action, tx.session_id, tx.feedback_session_id = "drop_item", 15, 15
    tx.reason, tx.dispatched, tx.effect = "native_input_held", false, "unknown"
    e.ctx.tick.control_release_pending = true
    local lines = #e.messages
    assert(not e.step(7) and not e.stopped and e.q.phase == "wait_coupon_result")
    assert(not e.step(150) and not e.stopped and #e.messages == lines + 1 and #e.drops == 1)
    assert(e.messages[#e.messages]:find("证书") and not e.messages[#e.messages]:find("券"))
    e.ctx.tick.control_release_pending, e.c.drop_gate_open = false, false
    e.reject(reason)
    assert(not e.step() and e.stopped and not e.state.sharing)
    assert(not e.step(2) and #e.drops == 1 and not e.q.collected)
    e.stock(1, 26)
    e.c.drop_gate_open = true
    assert(not e.step() and #e.drops == 2 and e.drops[2].ref == "next" and e.drops[2].count == 2)
    e.dispatched(15); e.stock(1, 24)
    assert(not e.step() and e.stopped and not e.state.sharing)
    assert(not e.step() and e.q.collected and e.q.phase == "assist" and e.talks == 1)
end

-- 已派发的一笔即使迟到，也只能核对这一笔的真实扣减。等待期间不再占用自保输入。
e = take(1, 9, 10)
e.dispatched(15)
assert(not e.step(7) and e.stopped and e.q.phase == "wait_coupon_result")
assert(not e.step(30) and #e.drops == 1 and not e.q.collected)
e.stock(10)
assert(not e.step() and not e.state.sharing)
assert(not e.step() and e.q.collected and #e.drops == 1)

-- 拒绝、失去回执、他人回执、总数或源槽不符都不补丢，也不宣告收齐。
for _, result in ipairs({"reject", "lost", "foreign", "count", "slot"}) do
    e = take(1, 9, 10)
    if result == "reject" then e.reject("drop_source_changed")
    elseif result == "lost" then e.reject("drop_gate_interrupted"); e.ctx.game.player.status().slots.transaction.feedback_session_id = 27
    elseif result == "foreign" then e.dispatched(22); e.stock(10)
    else
        e.dispatched(15)
        if result == "count" then e.stock(9) elseif result == "slot" then e.stock(0, 10) end
    end
    local status = e.step()
    if not status then status = e.step(7) end
    assert(status == "failed" and e.stopped and not e.q.collected and #e.drops == 1)
end

-- 题目未知、错答、库存不符都不能报到或再次申请兑换。
e = setup()
assert(e.page(wrong) == "failed" and e.stopped)
e = setup()
assert(not e.page(questions[1][1]))
e.q.coupons, e.q.returning = 9, true
assert(e.step() == "failed" and e.stopped and e.talks == 1)
-- 实机法师 25/25 后多一张，落地时动作已空闲，但操作背包仍会弹窗。
e = setup()
assert(not e.page(questions[4][1]))
e.floor(); e.stock(25)
assert(not e.step() and e.q.collected and e.skill)
e.stock(26)
assert(not e.step() and e.q.phase == "assist" and e.skill)
e.c.x, e.c.y, e.c.drop_gate_open = -594, 126, false
assert(not e.step() and not e.skill and not e.dir and not e.pick)
assert(not e.step(7) and not e.state.sharing and #e.drops == 0)
e.c.drop_gate_open = nil
assert(not e.step() and #e.drops == 0)
e.c.drop_gate_open = true
e.stock(0, 26)
assert(not e.step() and #e.drops == 1 and e.drops[1].count == 1 and e.drops[1].ref == "next")
e.c.drop_gate_open = false
e.dispatched(15); e.stock(0, 25)
assert(not e.step() and e.stopped and not e.state.sharing)
e.floor()
assert(not e.step() and e.q.phase == "assist" and e.skill and #e.drops == 1)

-- 已报满仍可能被宠物捡进新券，不能每来一张就中断战斗发起丢物事务。
for _, leader in ipairs({false, true}) do
    local a = setup(leader)
    if not leader then assert(not a.page(questions[1][1])) end
    local keep = leader and 0 or 10
    a.floor(); a.stock(keep)
    assert(not a.step() and a.skill and not a.pick)
    a.q.pickups = {{seq = 1, object_id = 61, character_id = a.c.id, pet = true}}
    a.scene.drops = {}
    a.stock(keep + 1)
    assert(not a.step() and a.q.phase == "assist" and a.skill and #a.drops == 0)
    a.stock(keep + 2)
    a.q.returning = true
    assert(not a.step() and a.dir == "down" and #a.drops == 0)
    a.c.x, a.c.y = 200, 110
    assert(not a.step() and #a.drops == 1 and a.drops[1].count == 2)
    a.dispatched(15); a.stock(keep)
    assert(not a.step() and a.stopped)
    assert(not a.step() and a.dir == "right" and #a.drops == 1)
end
e = setup()
assert(not e.page(questions[1][1]))
e.q.coupons, e.q.returning = 10, true
assert(e.page(wrong) == "failed" and e.stopped and e.talks == 2)
e = setup()
assert(not e.page(questions[1][1]))
e.q.coupons, e.q.returning = 10, true
assert(not e.page(success))
e.q.coupons, e.q.passes = 0, nil
assert(not e.step(2))
e.q.passes = 1
assert(e.step() == "gathered" and e.talks == 2)
e = setup()
assert(not e.page(questions[1][1]))
e.q.coupons, e.q.returning = 10, true
assert(not e.page(success))
e.q.passes = 1
assert(not e.step())
e.q.passes, e.q.coupons = 2, 0
assert(not e.step())
assert(e.step(6) == "failed" and e.stopped and e.talks == 2)

-- 中绳起跳、场景里其它层的掉落、库存不可读时停手。
e = setup()
assert(not e.page(questions[1][1]))
e.c.x = -437
assert(not e.step() and e.dir == "up" and e.jump)
e.c.on_rope, e.c.on_ground, e.c.y = true, false, -300
e.scene.drops = {{item_id = 4001007, x = -590, y = -218, landed = true}}
assert(not e.step() and e.dir == "left" and e.jump and not e.pick)
e.q.coupons = nil
assert(not e.step() and not e.pick and not e.jump and not e.dir)

-- 20/35 时抵达绳底恰逢续盾。原生只消费按下边沿，同一拍撤下再按不会触发第二次跳跃。
do
    local a = setup()
    assert(not a.page(questions[2][1]))
    a.q.coupons, a.c.x, a.c.y, a.c.action_idle = 20, -438, 121, false
    assert(not a.step() and not a.jump and a.dir == "up")
    a.c.action_idle = true
    assert(not a.step() and a.jump)
    -- 即使更新延迟，下一拍仍要完整放键；保持上方向，等角色实际离地或重试。
    assert(not a.step(0.6) and not a.jump and a.dir == "up")
    assert(not a.step(0.5) and a.jump and a.dir == "up")
    a.c.on_ground, a.c.y = false, 55
    assert(not a.step() and not a.jump and a.dir == "up")
    a.c.x, a.c.on_rope = -437, true
    assert(not a.step() and not a.jump and a.dir == "up" and a.q.coupons == 20)
end

-- 原版从绳底挂上时横坐标还在归中。此时向右蹬会落回底层，白跑一趟。
do
    local a = setup()
    assert(not a.page(questions[2][1]))
    a.c.x, a.c.y = -434, 121
    assert(not a.step() and a.jump and a.dir == "up")
    a.c.on_ground, a.c.on_rope, a.c.y = false, false, 113
    assert(not a.step() and not a.jump and a.dir == "up")
    a.c.on_rope, a.c.x, a.c.y = true, -436, 43
    assert(not a.step() and not a.jump and a.dir == "up")
    a.c.x, a.c.y = -437, 40
    assert(not a.step() and not a.jump and a.dir == "up")
    -- 真正的另一条绳仍要离开。
    a.c.x, a.c.y = -337, -1040
    assert(not a.step() and a.jump and a.dir == "right")
end

-- 实测右侧斜坡 x=96..226 横穿短绳却抓不住。先下跳到底层，再沿底层回中绳。
e = setup()
assert(not e.page(questions[2][1]))
e.q.coupons = 29
e.c.x, e.c.y, e.c.physics.velocity.x = 140, -152, 75
assert(not e.step() and e.dir == "down" and not e.jump)
assert(not e.step(0.1) and e.dir == "down" and e.jump)
e.c.x, e.c.y = 96, 121
assert(not e.step(0.8) and e.dir == "left" and not e.jump)
e.c.x, e.c.physics.velocity.x = -437, 0
assert(not e.step() and e.dir == "up" and e.jump and not e.pick)

-- 四人局的第三位队员也能独立巡台；攀绳可能没有速度样本。
e = setup()
e.q.members, e.q.crew = {21, 37, 96, 104}, {21, 37, 96}
assert(not e.page(questions[7][1]))
e.c.x, e.c.y, e.c.on_rope, e.c.on_ground, e.c.physics = -437, -300, true, false, nil
assert(not e.step() and e.dir == "up" and not e.jump)
e.c.y = -810
assert(not e.step() and e.dir == "left" and e.jump)

-- 队长靠中绳重选。密集小台上挥击过，掉到底层后还有另一只怪可打。
local function climb(award)
    local a = setup(true)
    local c, lines = a.c, {}
    a.ctx.game.log = function(line) lines[#lines+1] = line end
    for i = 1, 6 do
        a.scene.monsters[i] = {object_id = i, template_id = 9300001, x = -150, y = -898, active = true,
            hp_source = "server_mob_hp", hp_sequence = 1, hp_percent = 100,
            attack_rect = {left = -166, right = -134, top = -932, bottom = -898}}
    end
    c.on_ground, c.on_rope, c.x = false, true, -437
    for y = -240, -1240, -100 do c.y = y; a.step(1) end
    assert(not a.jump and a.dir == "up")
    c.y = -1460
    a.step(1)
    assert(a.jump and a.dir == "right" and lines[1]:find("接战 台9"))
    a.scene.monsters[7] = {object_id = 7, template_id = 9300001, x = -240, y = -346}
    c.on_ground, c.on_rope, c.x, c.y = true, false, -232, -898
    a.step(0.6)
    assert(a.attacks == 1)
    if award then
        local at = a.ctx.tick.time
        a.ctx.shared = { read = function()
            return {session_id = "resident-map-heat", scope = "scene", value = {
                actor = c.id, worker = award, at = at, sequence = 1, scene = 1}}
        end }
        a.ctx.game.world.scene_generation = 1
    end
    a.scene.monsters[1].hp_sequence, a.scene.monsters[1].hp_percent = 2, 95
    c.hp, c.on_ground = 80, false
    a.step(0.3)
    c.y, c.on_ground = -898, true
    a.step(0.3) -- 受击又落回原台，不算掉台。
    assert(#lines == 1 and a.attacks == 2)
    c.on_ground = false
    a.step(0.3)
    c.x, c.y, c.on_ground = -436, 110, true
    -- 回到底层后原目标的后续血量下降不再是这一趟的成果。
    a.scene.monsters[1].hp_sequence, a.scene.monsters[1].hp_percent = 3, 1
    a.step(1)
    c.x, c.y, c.on_ground, c.on_rope = -437, -240, false, true
    return a, lines
end

for _, award in ipairs({false, 77, 15}) do
    local a, log = climb(award)
    a.step(1)
    assert(log[2]:find("台9 fall") and log[2]:find("恢复2.0", 1, true) and log[2]:find("损血20"))
    if award == 15 then
        assert(log[2]:find("进展1.00", 1, true) and not log[3]:find("9暂让"))
    else
        assert(log[2]:find("进展0.05", 1, true) and log[3]:find("接战 台2") and log[3]:find("9暂让"))
        a.c.y = -440
        a.step()
        assert(a.jump and a.dir == "right")
    end
end

-- 实机从 2 掉到 1，若 1 只是借道，不能在此提前结算，让回绳的 6 秒吃掉暂缓。
for _, landing in ipairs({"fight", "empty", "unsafe"}) do
    local a = setup(true)
    a.floor()
    local m = a.scene.monsters[1]
    a.scene.monsters = {{object_id = 2, template_id = 9300001, x = -249, y = -345}}
    a.c.x, a.c.y = -310, -345
    a.step()
    a.c.on_ground, a.c.hp = false, 90
    a.step(0.4)
    a.c.on_ground, a.c.x, a.c.y = true, -700, -218
    if landing ~= "empty" then a.scene.monsters[2] = m end
    if landing == "unsafe" then
        require("lib.combat.field_yield").record(a.state.fields.book, 1, a.ctx.tick.time,
            {travel = 1, fight = 1, recovery = 0, loss = 80})
    end
    a.step(0.4)
    local f = a.state.fields
    if landing == "fight" then
        assert(f.book[2].recovery < 0.5 and f.trip.k == 1 and a.skill)
    else
        assert(not f.book[2])
        a.c.on_ground, a.c.x, a.c.y = false, -437, 60
        for i = 1, 6 do a.step(1) end
        -- 低台横跳时原生先报挂绳，尚差 6 像素。恢复应在这里结算，不丢掉实付时间。
        a.c.x, a.c.y, a.c.on_rope = -443, -253, true
        a.step(0.1)
        assert(f.book[2].recovery > 6 and not f.trip and not a.dir and not a.jump)
    end
end

-- 上次近台掉下去，暂让期间换台；恢复后不能只因为远台没试过、怪多就绕远。
do
    local a, fields = setup(true), require("lib.kpq.fields")
    local ctx, f = a.ctx, {book = {}, seen = {}}
    for i, k in ipairs({1, 9, 9, 9, 9, 9, 9, 9, 9, 9}) do
        local floor = fields.floors[k]
        a.scene.monsters[i] = {object_id = i, template_id = 9300001, x = floor.from, y = floor.y}
    end
    assert(fields.route(ctx, f, a.q) == 1)
    f.trip.landed, f.trip.air, ctx.tick.time = 1, 1.1, 6
    fields.finish(ctx, f, "fall")
    assert(fields.route(ctx, f, a.q) == 9)
    ctx.tick.time = 17.4
    fields.finish(ctx, f, "miss")
    assert(fields.route(ctx, f, a.q) == 1)
    fields.finish(ctx, f, "task")
    ctx.tick.time = 90
    assert(fields.route(ctx, f, a.q) == 1)
end

-- 实测台 6 去 8.7 秒、战 44.1 秒有一份进展。去程相近、未到就失败的台不能独享两秒快打假设。
do
    local a, fields = setup(true), require("lib.kpq.fields")
    local ctx, f = a.ctx, {book = {}, seen = {}}
    for i, k in ipairs({6, 8}) do
        local floor = fields.floors[k]
        a.scene.monsters[i] = {object_id = i, template_id = 9300001, x = floor.from, y = floor.y}
    end
    f.trip = {k = 6, start = 0, landed = 8.7, target = 1, loss = 0, progress = 1}
    ctx.tick.time = 52.8
    fields.finish(ctx, f, "leave")
    assert(fields.route(ctx, f, a.q) == 8)
    ctx.tick.time = 61.5
    fields.finish(ctx, f, "miss")
    ctx.tick.time = 72
    assert(fields.route(ctx, f, a.q) == 6)
    ctx.tick.time, f.trip.landed = 81, 81
    assert(fields.engage(ctx, f, 6, a.scene.monsters[1]))
    ctx.tick.time = 94
    assert(fields.engage(ctx, f, 6, a.scene.monsters[1]))
    -- 换去 8 号台还要计入上次未到的 8.7 秒：44.1 + 7.08 + 8.7。
    ctx.tick.time = 140
    assert(fields.engage(ctx, f, 6, a.scene.monsters[1]))
    ctx.tick.time = 141
    assert(not fields.engage(ctx, f, 6, a.scene.monsters[1]))
    assert(fields.route(ctx, f, a.q) == 8)
end

-- 反复回绳的时间足以让旧风险过期，但不能因此忘记低产路线的账。
-- 用原版三人局的实测行程固定重放；不把这个压力测试当作通关成绩。
do
    local a, fields = setup(true), require("lib.kpq.fields")
    local ctx, f = a.ctx, {book = {}, seen = {}}
    a.c.hp, a.c.max_hp, a.c.y, a.c.on_rope = 1376, 1376, -232, true
    local samples = {
        [1] = {1, 8.9, 5.3, 0.13, 690},
        [2] = {2.3, 2.5, 5.5, nil, 342},
        [3] = {5.4, 0, 0, nil, 173},
        [4] = {6.7, 8.4, 8.4, 0.06, 512},
        [6] = {8.9, 32, 0, 1, 1895},
    }
    for k in pairs(samples) do
        local floor = fields.floors[k]
        a.scene.monsters[#a.scene.monsters+1] = {object_id = k, template_id = 9300001, x = floor.from, y = floor.y}
    end
    local productive = 0
    while ctx.tick.time < 1800 do
        if fields.route(ctx, f, a.q) then
            assert(fields.depart(ctx, f))
            local v = f.trip
            local go, fight, recovery, progress, loss = table.unpack(samples[v.k], 1, 5)
            v.loss, v.progress = loss, progress
            if fight > 0 then v.landed, v.target = v.start + go, v.k end
            if recovery > 0 then v.air = v.landed + fight end
            ctx.tick.time = v.start + go + fight + recovery
            fields.finish(ctx, f, recovery > 0 and "fall" or fight > 0 and "leave" or "miss")
            if v.k == 6 and v.start > 900 then productive = productive + fight end
            if recovery == 0 then ctx.tick.time = ctx.tick.time + 6 end
        else
            ctx.tick.time = ctx.tick.time + 0.5
        end
    end
    assert(productive > 0, "后半局应再次选择能稳定推进的平台")
end

-- 实机追 4 号台的券，爬到 -343 已被捡走。缺读不撤，确认消失后回到 1 的起跳高度。
do
    local a = setup()
    assert(not a.page(questions[1][1]))
    a.floor()
    a.scene.drops[1].x, a.scene.drops[1].y = -651, -476
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -232, false, true
    a.step()
    assert(a.dir == "up" and not a.jump)
    a.c.y, a.scene.drops, a.scene.drops_complete = -343, {}, false
    a.step()
    assert(a.dir == "up" and not a.jump)
    a.scene.drops_complete, a.scene.drops = true, {{object_id = 61, x = -651, y = -476}}
    a.step()
    assert(a.dir == "up" and not a.jump)
    a.scene.drops = {}
    a.step()
    assert(a.dir == "down" and not a.jump)
    a.c.y = -275
    a.step()
    assert(a.dir == "up" and not a.jump)
    a.c.y = -288
    a.step()
    assert(a.dir == "left" and a.jump and not a.state.fields.book[4])
end

-- 两人追同一张券，各从 -1240 附近起跳 8 次全落在下方。台沿 x=-272，绳顶 y=-1471。
for _, outcome in ipairs({"land", "miss", "another", "local", "retry"}) do
    local a = setup()
    assert(not a.page(questions[1][1]))
    local coupon = {object_id = 50, item_id = 4001007, x = -89, y = -906, landed = true}
    a.scene.drops = {coupon}
    a.c.x, a.c.on_ground, a.c.on_rope = -437, false, true
    for y = -240, -1440, -100 do
        a.c.y = y
        a.step(1)
        assert(not a.jump and a.dir == "up")
    end
    a.c.y = -1460
    a.step()
    assert(a.jump and a.dir == "right")
    a.c.on_ground, a.c.on_rope = true, false
    if outcome == "land" then
        a.c.x, a.c.y = -248, -898
        a.step(1.2)
        assert(a.dir == "right" and not a.jump and not a.pick)
    else
        a.c.x, a.c.y = -230, -619
        a.scene.monsters = {{object_id = 41, template_id = 9300001, x = -80, y = -590,
            attack_rect = {left = -123, top = -620, right = -37, bottom = -590}}}
        a.step(1.3)
        assert(a.skill and not a.state.fields.book[9])
    end
    if outcome == "local" or outcome == "land" then
        a.c.x, a.c.y = coupon.x, coupon.y
        a.step()
        assert(a.pick and not a.skill)
    else
        if outcome == "another" then coupon.object_id = 51 end
        if outcome == "retry" then for _ = 1, 15 do a.step(1) end end
        a.scene.monsters[2] = {object_id = 42, template_id = 9300001, x = -640, y = -218}
        a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -240, false, true
        a.step(1)
        assert(a.state.fields.trip.k == (outcome == "miss" and 1 or 9))
    end
end

-- 已知上次实际落点和回绳代价。离绳前只短等可能挤占该落点的怪，落券和借道不等。
for _, mode in ipairs({"clear", "busy", "moving", "pickup", "unknown", "overrun", "new"}) do
    local a = setup(mode ~= "pickup" and mode ~= "new")
    if not a.q.is_leader then assert(not a.page(questions[1][1])) end
    a.floor()
    a.scene.drops = {}
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -285, false, true
    a.step()
    assert(a.jump and a.dir == "left")
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -516, -211, true, false
    a.step(0.6)
    a.c.hp, a.c.on_ground = 90, false
    a.step(0.1)
    a.c.x, a.c.y, a.c.on_rope = -437, -285, true
    a.step(1)
    assert(not a.jump)
    local m = a.scene.monsters[1]
    m.x = -516
    m.attack_rect.left, m.attack_rect.right = -533, -499
    if mode == "moving" then
        m.x, m.attack_rect.left, m.attack_rect.right, m.velocity = -576, -593, -559, {x = 100}
    elseif mode == "pickup" then
        a.scene.drops = {{item_id = 4001007, x = -596, y = -226, landed = true}}
    elseif mode == "unknown" then
        m.attack_rect = nil
    end
    a.step(1.9)
    if mode ~= "pickup" and mode ~= "unknown" then
        assert(not a.jump and not a.dir)
        if mode == "clear" then m.x, m.attack_rect.left, m.attack_rect.right = -720, -737, -703 end
        if mode == "overrun" then a.ctx.tick.overrun = true end
        if mode == "new" then a.scene.drops = {{item_id = 4001007, x = -230, y = -346, landed = true}} end
        a.step((mode == "clear" or mode == "new") and 0.1 or 1.05)
    end
    if mode == "new" then assert(not a.jump and a.dir == "up") else assert(a.jump and a.dir == "left") end
end

-- 奖励在落台后才读到：只认接战期间产生的贡献，不把恢复期间的新奖励算回原台。
for _, offset in ipairs({-0.1, 0.1}) do
    local a = setup(true)
    a.floor()
    a.ctx.game.world.scene_generation = 8
    a.step()
    a.c.on_ground = false
    a.step(0.5)
    local at = a.ctx.tick.time + offset
    a.ctx.shared = {read = function()
        return {session_id = "resident-map-heat", scope = "scene", value = {
            actor = a.c.id, worker = 15, at = at, sequence = 2, scene = 8}}
    end}
    a.c.x, a.c.y, a.c.on_rope = -437, -250, true
    a.step(0.3)
    assert(a.state.fields.book[1].progress == (offset < 0 and 1 or 0))
end

-- 同台有人、单次掉血或队友打得慢不排除合击；赶到之前就会打完才让出。
for _, remaining in ipairs({80, 79, 78, 20}) do
    local a = setup(true)
    a.q.members, a.q.all = {104, 96}, true
    a.q.players[96] = {x = -660, y = -218}
    a.scene.monsters = {{object_id = 21, template_id = 9300001, x = -700, y = -218,
        hp_source = "server_mob_hp", hp_sequence = 1, hp_percent = 80},
        {object_id = 22, template_id = 9300001, x = -240, y = -346}}
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -190, false, true
    a.step()
    local mob = a.scene.monsters[1]
    if remaining < 80 then mob.hp_sequence, mob.hp_percent = 2, 79 end
    a.step(0.3)
    if remaining < 79 then mob.hp_sequence, mob.hp_percent = 3, remaining end
    a.c.y = -300
    a.step(0.3)
    if remaining == 20 then assert(not a.jump and a.dir == "up") else assert(a.jump and a.dir == "left") end
end
do
    local a, log = climb()
    a.scene.monsters[7] = nil
    a.step(1)
    assert(not a.dir and not a.jump and log[3]:find("等待"))
    a.step(1)
    assert(not a.dir and #log == 3)
    a.q.returning = true
    a.step()
    assert(a.jump and a.dir == "right")
end

-- 借道 6 去 5，实机见过的 6→9 隔台机会也可接战。首拍缺读不能直接下跳。
do
    local a = setup(true)
    a.scene.monsters = {{object_id = 11, template_id = 9300001, x = -720, y = -675}}
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -1055, false, true
    a.step()
    assert(a.jump and a.state.fields.trip.k == 5)
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -538, -891, true, false
    a.scene.monsters_complete = false
    a.step(0.6)
    assert(not a.dir and not a.jump and not a.skill)
    a.scene.monsters_complete = true
    a.scene.monsters[2] = {object_id = 39, template_id = 9300001, x = -245, y = -897,
        attack_rect = {left = -288, top = -926, right = -202, bottom = -897}}
    a.step()
    assert(a.skill == 2001005 and a.state.fields.trip.k == 6 and a.state.fields.trip.target_floor == 9)
end

-- 进展跟实际对象，路线与失台记在脚下。
do
    local a = setup(true)
    local m = {object_id = 71, template_id = 9300001, x = 20, y = -357, active = true,
        hp_source = "server_mob_hp", hp_sequence = 1, hp_percent = 90,
        attack_rect = {left = 3, right = 37, top = -385, bottom = -357}}
    a.scene.monsters = {m}
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -160, -346, true, false
    a.step(0.6)
    assert(a.skill == 2001005 and not a.jump and not a.dir and a.state.fields.trip.k == 2)
    m.hp_sequence, m.hp_percent = 2, 60
    a.step(0.4)
    assert(a.state.fields.trip.progress == 0.3 and a.attacks == 2)
    -- 怪走远后不再持续对空施法。
    m.x, m.attack_rect.left, m.attack_rect.right = 292, 275, 309
    a.step(0.3)
    assert(not a.skill and a.attacks == 2)
    a.step(1.2)
    assert(not a.jump and a.state.fields.book[2].progress == 0.3)
    a.step(1)
    assert(a.dir == "left" and not a.jump)
end

-- 旧版实测 +1437.929：台 2 右端朝右，台 3 鳄鱼受击框已进射程，下一拍却跳进缺口。
-- 首次落脚读数不完整也要让下一拍有机会复核；忙拍不能把意图当成战果。
do
    local a = setup(true)
    a.scene.monsters = {{object_id = 176, template_id = 9300001, active = true, x = 88, y = -341,
        attack_rect = {left = 44, top = -370, right = 129, bottom = -340}}}
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -440, false, true
    a.state.empty = -10
    a.step()
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -178, -345, true, false
    a.scene.monsters_complete = false
    a.step(0.6)
    assert(not a.dir and not a.jump and not a.skill)
    a.scene.monsters_complete, a.c.action_idle = true, false
    a.step(0.05)
    assert(a.skill == 2001005 and not a.jump and not a.dir and not a.state.fields.trip.progress)
    -- 连续没有任何进展，超过借道 8 再到 3 的估计时间（9.08 秒）后撤下攻击。
    for i = 1, 20 do a.step(0.5) end
    assert(not a.skill and a.state.fields.book[2].missed > 0)
end

-- 实测 +92.862：两侧都在射程内，不因脚下刷怪就掉头，也不因对岸残血就强制回头。
for _, facing in ipairs({"right", "left"}) do
    local a = setup(true)
    a.c.x, a.c.y, a.ctx.game.world.facing = -174, -344, facing
    local across = {object_id = 21, template_id = 9300001, active = true, x = 44, y = -339,
        hp_source = "server_mob_hp", hp_sequence = 3, hp_percent = 22,
        attack_rect = {left = 5, top = -386, right = 96, bottom = -339}}
    local near = {object_id = 27, template_id = 9300001, active = true, x = -233, y = -345,
        attack_rect = {left = -276, top = -375, right = -190, bottom = -345}}
    a.scene.monsters = {near, across}
    a.step()
    assert(a.skill == 2001005 and not a.dir and not a.jump)
    assert(a.state.fields.trip.target == (facing == "right" and 21 or 27))
    -- 目标离场后重新判断，转向另一侧，不锁目标。
    if facing == "right" then across.active = false else near.active = false end
    a.step()
    assert(not a.skill and a.dir == (facing == "right" and "left" or "right"))
end

-- 转身还没有提交攻击，队友在对岸打掉的半条血不能算成本站台的成果。
do
    local a = setup(true)
    a.c.x, a.c.y, a.ctx.game.world.facing = -160, -346, "left"
    a.q.members, a.q.all, a.q.players[96] = {104, 96}, true, {x = 25, y = -357}
    local m = {object_id = 17, template_id = 9300001, active = true, x = 20, y = -357,
        hp_source = "server_mob_hp", hp_sequence = 1, hp_percent = 90,
        attack_rect = {left = 3, right = 37, top = -385, bottom = -357}}
    a.scene.monsters = {m}
    a.step()
    assert(a.dir == "right" and not a.skill)
    m.hp_sequence, m.hp_percent = 2, 40
    a.step(0.3)
    local f = a.state.fields
    assert(not f.trip.progress and a.attacks == 0 and a.dir == "right")
    a.ctx.game.world.facing = "right"
    a.step(0.3)
    assert(a.skill == 2001005 and not f.trip.progress)
end

-- 反向可转身，当前朝向不符时不直接施法。只有隔台可打时不为远处的同台怪放弃机会。
do
    local a = setup(true)
    a.c.x, a.c.y = 20, -357
    a.scene.monsters = {
        {object_id = 1, template_id = 9300001, x = 329, y = -357,
            attack_rect = {left = 320, right = 338, top = -383, bottom = -357}},
        {object_id = 2, template_id = 9300001, x = -160, y = -346,
            attack_rect = {left = -177, right = -143, top = -374, bottom = -346}},
    }
    a.step()
    assert(a.dir == "left" and not a.jump and not a.skill)
    a.ctx.game.world.facing = "left"
    a.step()
    assert(a.skill == 2001005 and not a.jump and not a.dir)
end

-- 隔台不能用目测距离替代技能、方向、地形或可见性证据。取券仍具有优先权。
for _, case in ipairs({"rect", "scene", "blocked", "mp", "low", "pick", "hold"}) do
    local a = setup(case ~= "pick")
    if case == "pick" then
        assert(not a.page(questions[1][1]))
        a.scene.drops = {{item_id = 4001007, x = -160, y = -346, landed = true}}
    end
    a.c.x, a.c.y = -160, -346
    local m = {object_id = 4, template_id = 9300001, x = 20, y = -357,
        attack_rect = {left = 3, right = 37, top = -385, bottom = -357}}
    a.scene.monsters = {m}
    if case == "rect" then m.attack_rect = nil end
    if case == "scene" then a.scene.monsters_complete = false end
    if case == "low" then a.c.hp = 21 end
    if case == "hold" then a.q.hold = true end
    if case == "mp" then a.c.mp = 0 end
    if case == "blocked" then
        a.c.skills = {[2001004] = {level = 1, resource = {mpCon = 6, mad = 20}}}
        a.ctx.game.attack_terrain = function() return false end
    end
    a.step()
    assert(not a.skill and not a.jump and (case ~= "pick" or a.pick))
end

-- 两台间有 97 像素缺口，实机追 (46,-350) 的券时反复跳落底层。借道 8，从重叠处下跳。
do
    local a = setup()
    assert(not a.page(questions[1][1]))
    a.q.coupons, a.c.x, a.c.y = 9, -160, -346
    a.scene.monsters = {{object_id = 1, template_id = 9300001, x = -220, y = -346},
        {object_id = 2, template_id = 9300001, x = 20, y = -357}}
    a.scene.drops = {{item_id = 4001007, x = -700, y = -218, landed = true}}
    a.step()
    assert(a.dir == "left" and not a.jump and not a.skill)
    a.scene.drops[1] = {object_id = 129, item_id = 4001007, x = 46, y = -350, landed = true}
    a.step()
    assert(a.dir == "left" and not a.jump and not a.skill)
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -435, false, true
    a.step()
    assert(not a.jump and a.dir == "up" and a.state.fields.trip.k == 3)
    a.c.y = -842
    a.step()
    assert(a.dir == "right" and a.jump)
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -302, -624, true, false
    a.step(0.8)
    assert(a.dir == "right" and not a.jump)
    a.c.x, a.c.y = 46, -614
    a.step()
    assert(a.dir == "down" and not a.jump)
    a.step(0.09)
    assert(a.dir == "down" and a.jump)
    a.c.x, a.c.y = 46, -340
    a.step(0.6)
    assert(a.pick and not a.jump)
end

-- 离绳后还要在借道平台复核。缺读不撤，确认消失立即接战，换券后只给新券记空跑。
for _, replacement in ipairs({false, true}) do
    local a = setup()
    assert(not a.page(questions[1][1]))
    a.scene.drops = {{object_id = 129, item_id = 4001007, x = 46, y = -350, landed = true}}
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -842, false, true
    a.step()
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -302, -624, true, false
    a.scene.monsters = {{object_id = 1, template_id = 9300001, x = -160, y = -620,
        attack_rect = {left = -203, top = -649, right = -117, bottom = -620}}}
    a.scene.drops_complete, a.scene.drops = false, {}
    a.step(0.8)
    assert(a.dir == "right" and not a.skill)
    a.scene.drops_complete = true
    if replacement then a.scene.drops[1] = {object_id = 130, item_id = 4001007, x = 46, y = -350, landed = true} end
    a.step()
    if replacement then
        assert(a.dir == "right" and not a.skill)
        a.c.x, a.c.y = -220, -346
        a.step(0.6)
        local detours = a.state.fields.detours
        assert(detours[130] and not detours[129])
    else
        assert(a.skill == 2001005 and not a.dir and not a.state.fields.detours)
    end
end

-- 已在上层才看到下方的券也要记录取券行程，不因每拍都看得到而重置起点。
for _, pos in ipairs({{-301, -624, 46, -350, -230, -346}, {-535, -891, -770, -675, -650, -476}}) do
    local a = setup()
    assert(not a.page(questions[1][1]))
    a.c.x, a.c.y = pos[1], pos[2]
    a.scene.drops = {{object_id = 129, item_id = 4001007, x = pos[3], y = pos[4], landed = true}}
    a.step()
    local t = a.ctx.tick.time
    a.step(1)
    assert(a.state.fields.trip.start == t)
    a.c.x, a.c.y = pos[5], pos[6]
    a.step(0.5)
    assert(a.state.fields.detours[129].travel == a.ctx.tick.time - t)
end

-- 出发时有足够生命，借道时受击后不再适合下跳；不能拿旧的取券目标越过风险判定。
do
    local a = setup()
    assert(not a.page(questions[1][1]))
    local book = {}
    require("lib.combat.field_yield").record(book, 3, a.ctx.tick.time,
        {travel = 2, fight = 1, recovery = 1, loss = 50, lost = true})
    a.state.fields = {book = book, seen = {}}
    a.scene.drops = {{object_id = 129, item_id = 4001007, x = 46, y = -350, landed = true}}
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -842, false, true
    a.step()
    assert(a.jump and a.state.fields.trip.k == 3)
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope, a.c.hp = -302, -624, true, false, 50
    a.step(0.8)
    assert(not a.state.fields.trip and not a.dir and not a.jump)
end

-- 取券可以越过接战暂缓，但不能越过风险判定。落地与中绳采用同一口径。
for _, hp in ipairs({50, 100}) do
    local a = setup()
    assert(not a.page(questions[1][1]))
    a.floor()
    local book = {}
    require("lib.combat.field_yield").record(book, 2, a.ctx.tick.time,
        {travel = 2, fight = 1, recovery = 1, loss = 50, lost = true})
    a.state.fields = {book = book, seen = {}}
    a.scene.drops = {{item_id = 4001007, x = -180, y = -346, landed = true}}
    a.c.hp = hp
    a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -437, -300, false, true
    a.step()
    if hp == 50 then assert(a.jump and a.dir == "left") else assert(not a.jump and a.dir == "up") end
    if hp == 50 then
        a.c.x, a.c.y, a.c.on_ground, a.c.on_rope = -700, -218, true, false
        a.step(0.6)
        assert(a.skill and not a.jump)
    end
end

-- 别的台仅用 0.2 秒打掉 1% 血，不能据此压低台 2 的生命风险。
do
    local a, fields = setup(), require("lib.kpq.fields")
    local ctx, f = a.ctx, {book = {}, seen = {}}
    a.c.y, a.c.hp, a.c.on_rope = -232, 75, true
    require("lib.combat.field_yield").record(f.book, 2, 0, {travel = 2, fight = 1, recovery = 1, loss = 50, lost = true})
    f.trip = {k = 1, start = 0, landed = 0, target = 1, loss = 0, progress = 0.01}
    ctx.tick.time = 0.2
    fields.finish(ctx, f, "leave")
    ctx.tick.time = 0.4
    assert(not fields.can_collect(ctx, f, 2))
    ctx.tick.time = 61
    assert(fields.can_collect(ctx, f, 2))
end

-- 队友持续在打，法师抵达空台后仍应原地合击，不能因为目标已有进展就离开。
do
    local a = setup(true)
    a.c.x, a.c.y, a.c.on_ground = -160, -346, false
    a.q.members, a.q.all, a.q.players[96] = {104, 96}, true, {x = 15, y = -357}
    local m = {object_id = 2, template_id = 9300001, x = 20, y = -357, hp_source = "server_mob_hp",
        attack_rect = {left = 3, right = 37, top = -385, bottom = -357}}
    a.scene.monsters = {m}
    for i = 1, 10 do
        m.hp_sequence, m.hp_percent = i, 100 - 5*i
        a.step(0.25)
        assert(not a.jump)
    end
    a.c.on_ground = true
    a.step()
    assert(a.skill == 2001005 and not a.dir and not a.jump and not a.state.fields.trip.progress)
end

-- 只在 clear 后过门，移到门前松键站稳，按上一次，换图等主控确认。
e = setup()
assert(e.gate(0) == "failed" and e.stopped)
e = setup()
e.q.clear = true
e.c.x = 480 -- 刚把通行证送到靠左的玩家身旁
assert(not e.gate(0) and e.dir == "right")
e.c.x, e.c.physics.velocity.x = 716, 20
assert(not e.gate(0.1) and not e.dir)
e.c.x, e.c.y, e.c.physics.velocity.x = 713, 115, 0
assert(not e.gate(0.1) and not e.dir)
assert(not e.gate(0.25) and not e.dir)
e.c.physics.velocity.x = 8
assert(not e.gate(0.1) and not e.dir)
e.c.physics.velocity.x = 0
assert(not e.gate(0.1) and not e.dir)
assert(not e.gate(0.33) and e.dir == "up")
assert(not e.gate(0.4) and not e.dir)
assert(e.gate(5) == "failed" and e.stopped)
-- 原生拒绝和换窗都不能重发。瞬时忙只在已确认没有派发时可重新申请。
for _, reason in ipairs({"npc_target_changed", "npc_page_mismatch", "dialog_changed"}) do
    e = setup()
    e.step(); e.step()
    e.reject("npc_talk_busy")
    e.step(); e.step(0.3)
    assert(e.talks == 2)
    e.d.dialog_open, e.d.dialog_address, e.d.lines, e.d.npc_id = true, "0xAA", {questions[1][1]}, 9020001
    e.step(); e.step()
    assert(e.replies == 0)
    if reason == "dialog_changed" then e.d.dialog_address = "0xBB"
    else
        e.step(); e.step(0.3)
        assert(e.replies == 1)
        e.reject(reason)
    end
    local status, err = e.step()
    assert(status == "failed" and err == reason and e.replies <= 1)
end
e = setup()
e.step(); e.step()
e.d.dialog_open, e.d.dialog_address, e.d.lines, e.d.npc_id = true, "0xAA", {questions[1][1]}, 9020001
e.step(); e.step(); e.step()
-- 拼接正文相同但分行或按钮变了，重新计时。不发试探点击。
local text = questions[1][1]
e.d.lines = {text:sub(1, 3), text:sub(4)}
e.step(0.3)
e.d.buttons[1].game_y = 412
e.step(0.3)
e.step(0.2)
assert(e.replies == 0)
e.step(0.1)
assert(e.replies == 1)
e.d.lines = {}
for _ = 1, 6 do assert(not e.step() and e.q.phase == "question" and e.replies == 1) end
e.d.dialog_open, e.d.focused_talk_dialog_open = false, nil
assert(not e.step() and e.q.dialog)
e.d.focused_talk_dialog_open = false
assert(not e.step() and not e.q.dialog)
e = setup()
e.step(); e.step()
e.d.dialog_open, e.d.dialog_address, e.d.lines, e.d.npc_id = true, "0xAA", {text}, 9020001
e.d.buttons = {}
e.step(); e.step(); e.step()
local outcome, reason = e.step(8)
assert(outcome == "failed" and reason == "npc_button_unstable" and e.replies == 0)
print("kpq first: ok")
