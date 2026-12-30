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

-- 归属丢失、实际少扣/多扣、错槽、永久拒绝均不能补丢，也不能报满。
for _, fault in ipairs({ "lost", "foreign", "count", "slot", "restricted" }) do
    local bot = kpq.enter()
    local id = kpq.page(bot, question)
    bot.character.x, bot.character.y = -317, 102
    kpq.stock(bot, 26)
    local drop = bot:expect("drop_item")
    local reason = "drop_receipt_lost"
    if fault == "lost" then
        bot:feedback(drop, { session_id = "" })
    elseif fault == "foreign" then
        bot:feedback(drop, { session_id = "other", dispatched = true })
        kpq.stock(bot, 25)
    elseif fault == "restricted" then
        reason = "drop_item_restricted_or_unknown"
        bot:reject(drop, reason)
    else
        bot:dispatch(drop)
        kpq.stock(bot, fault == "count" and 24 or 25, fault == "slot" and 9 or 4)
        reason = "drop_count_changed"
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
