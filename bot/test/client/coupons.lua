local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")
local question = "收集与飞侠首次转职所需最低敏捷（DEX）相同数量的通行证。"

local c = kpq.enter()
local worker = kpq.page(c, question)
c.character.x, c.character.y = -317, 102
kpq.stock(c, 26)
c.character.drop_gate_open = false
c:advance(3000)
assert(c:count("drop_item") == 0, "角色空闲不代表背包可操作")
c.character.drop_gate_open = true
local first = c:expect("drop_item")
assert(first.count == 1 and first.ref == "first" and first.session_id == worker)
c:reject(first, "drop_gate_interrupted")
kpq.stock(c, 26, 7, "second")
local retry = c:expect("drop_item", 2)
assert(retry.at - first.at >= 1000 and retry.count == 1 and retry.ref == "second" and retry.session_id == worker)
c:dispatch(retry)
c:advance(10000)
assert(c:count("drop_item") == 2 and c:session(worker).status == "running")
assert(c:count("party") == 1 and c.calls.party[1].text:find("等证书退回", 1, true))
kpq.stock(c, 25, 7, "second")
assert(c:expect("party", 2).text == "证书收齐了，我继续帮忙。")
assert(c:count("drop_item") == 2 and c:session(worker).status == "running")
assert(c.held[1] == "left", "核实扣减后继续向中绳移动")

-- 报满后宠物再捡到券，爬绳和背包忙时仍走助攻路线；失效的余量不能沿用。
do
    local bot = kpq.enter()
    local id = kpq.page(bot, question)
    local actor = bot.character
    kpq.stock(bot, 25)
    assert(bot:expect("party").text == "证书收齐了，我继续帮忙。")
    actor.x, actor.y, actor.on_ground, actor.on_rope = -437, -160, false, true
    kpq.stock(bot, 29)
    bot:advance(600)
    assert(bot.held[1] == "up" and bot:count("drop_item") == 0)
    actor.x, actor.y, actor.on_ground, actor.on_rope = 545, 111, true, false
    bot:advance(600)
    assert(bot.held[1] == "left" and bot:count("drop_item") == 0, "交证区不退券")
    actor.x, actor.y = -317, 102
    kpq.stock(bot, 25)
    bot:advance(600)
    assert(bot.held[1] == "left" and bot:count("drop_item") == 0)
    actor.drop_gate_open = false
    kpq.stock(bot, 28)
    bot:advance(600)
    assert(bot.held[1] == "left" and bot:count("drop_item") == 0)
    actor.drop_gate_open = true
    kpq.stock(bot, 27, 8, "latest")
    local drop = bot:expect("drop_item")
    assert(drop.session_id == id and drop.ref == "latest" and drop.count == 2)
    bot:dispatch(drop)
    bot:advance(7200)
    assert(bot:count("drop_item") == 1 and bot:expect("party", 2).text:find("等证书退回", 1, true))
    kpq.stock(bot, 25, 8, "latest")
    bot:advance(1500)
    assert(bot.held[1] == "left" and bot:count("drop_item") == 1 and bot:count("party") == 2)
end

-- 全员报满后，即使已经在克鲁特身旁也要先让开位置，不能带余券换证。
do
    local bot = kpq.enter()
    kpq.page(bot, question)
    kpq.stock(bot, 25)
    local ready = bot:expect("party").text
    bot.inbox = { { channel = "party", sender = "队友", text = ready } }
    kpq.stock(bot, 26)
    bot:advance(600)
    assert(bot.held[1] == "left" and bot:count("drop_item") == 0 and bot:count("npc_talk") == 1)
    bot.character.x = 320
    local drop = bot:expect("drop_item")
    assert(drop.count == 1)
    bot:dispatch(drop)
    kpq.stock(bot, 25)
    bot:advance(600)
    assert(bot.held[1] == "right" and bot:count("drop_item") == 1)
end

-- 回程不等退券才下绳；到底层后，即便背包忙也不能越过余券直接换证。
do
    local bot = kpq.enter()
    kpq.page(bot, question)
    kpq.stock(bot, 25)
    local ready = bot:expect("party").text
    local actor = bot.character
    actor.x, actor.y, actor.on_ground, actor.on_rope = -437, -160, false, true
    kpq.stock(bot, 28)
    bot:advance(400)
    assert(bot.held[1] == "up")
    bot.inbox = { { channel = "party", sender = "队友", text = ready } }
    bot:expect("jump", bot:count("jump") + 1)
    assert(bot.held[1] == "right" and bot:count("drop_item") == 0)
    actor.x, actor.y, actor.on_ground, actor.on_rope = 320, 102, true, false
    actor.drop_gate_open = false
    bot:advance(1200)
    assert(#bot.held == 0 and bot:count("drop_item") == 0 and bot:count("npc_talk") == 1)
    actor.drop_gate_open = true
    local drop = bot:expect("drop_item")
    assert(drop.count == 3)
    bot:dispatch(drop)
    kpq.stock(bot, 25)
    actor.x, actor.y = 545, 111
    bot:expect("npc_talk", 2)
    assert(bot:count("drop_item") == 1)
end

-- 挂绳时不能等待地面速度。落地后仍需等背包可操作，实际大叠优先，一次退 7。
do
    local bot = kpq.enter()
    kpq.page(bot, "收集与二次转职所需最低等级相同数量的通行证。")
    local actor = bot.character
    actor.x, actor.y, actor.on_ground, actor.on_rope, actor.physics = -437, -353, false, true, nil
    kpq.stock(bot, 1)
    local big = { inventory_type = 4, slot = 5, item_id = 4001007, quantity = 36, drop_ref = "large" }
    bot.inventory.items[2] = big
    bot:expect("jump")
    assert(bot.held[1] == "right")
    actor.on_rope = false
    bot:advance(600)
    actor.x, actor.y, actor.on_ground, actor.physics = -286, 101, true, { velocity = { x = 0, y = 0 } }
    actor.drop_gate_open = nil
    bot:advance(300)
    assert(bot:count("drop_item") == 0 and bot:count("party") == 0)
    actor.drop_gate_open = true
    local drop = bot:expect("drop_item")
    assert(drop.ref == "large" and drop.count == 7)
    bot:dispatch(drop)
    big.quantity = 29
    assert(bot:expect("party").text == "证书收齐了，我继续帮忙。")
    bot:advance(1300)
    assert(bot:count("drop_item") == 1)
end

-- 归属丢失和永久拒绝不能补丢；有明确扣减时，少扣、多扣或换槽都算本次丢物已生效。
for _, fault in ipairs({ "lost", "restricted" }) do
    local bot = kpq.enter()
    local id = kpq.page(bot, question)
    bot.character.x, bot.character.y = -317, 102
    kpq.stock(bot, 26)
    local drop = bot:expect("drop_item")
    local reason = "drop_receipt_lost"
    if fault == "lost" then
        bot:feedback(drop, { session_id = "" })
    elseif fault == "restricted" then
        reason = "drop_item_restricted_or_unknown"
        bot:reject(drop, reason)
    end
    local message = bot:expect("party", 1, 7500).text
    -- 同一主控采样间隔内就失败时，主控尚未看到退券阶段，只能发首关通用告警。
    if reason == "drop_receipt_lost" then
        assert(message:find("别重复丢证书", 1, true), message)
    else
        assert(message:find("出错停了", 1, true), message)
    end
    bot:advance(1200)
    bot:expect_failure(id, reason)
    assert(bot:session(id).control_released)
    assert(bot:count("drop_item") == 1 and bot:count("party") == 1 and bot:count("npc_talk") == 1)
end

for _, fault in ipairs({ "foreign", "count", "slot" }) do
    local bot = kpq.enter()
    local id = kpq.page(bot, question)
    bot.character.x, bot.character.y = -317, 102
    kpq.stock(bot, 26)
    local drop = bot:expect("drop_item")
    if fault == "foreign" then
        bot:feedback(drop, { session_id = "other", dispatched = true })
        kpq.stock(bot, 25)
    else
        bot:dispatch(drop)
        kpq.stock(bot, fault == "count" and 24 or 25, fault == "slot" and 9 or 4)
    end
    bot:advance(1500)
    assert(bot:session(id).status == "running" and bot:count("drop_item") == 1)
end

-- 已发输入等待原版过门禁时，外部弹窗和缺读不是撤销依据；关窗后只认原来的回执。
do
    local bot = kpq.enter()
    kpq.page(bot, question)
    bot.character.x = -317
    kpq.stock(bot, 26)
    local drop = bot:expect("drop_item")
    bot:advance(7000)
    assert(bot:session(drop.session_id).status == "running" and bot:count("drop_item") == 1)
    assert(bot:expect("party").text:find("等证书退回", 1, true))
    bot.dialog.dialog_open = true
    bot:advance(7200)
    assert(bot:count("drop_item") == 1 and bot:count("npc_reply") == 1)
    bot.dialog.dialog_open = false
    bot:dispatch(drop)
    bot.inventory.checksums_valid = false
    kpq.stock(bot, 25)
    bot:advance(1000)
    assert(bot:count("party") == 1)
    bot.inventory.checksums_valid = true
    assert(bot:expect("party", 2).text == "证书收齐了，我继续帮忙。")
    assert(bot:count("drop_item") == 1)
end
