local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local function stock(c, ...)
    for slot, id in ipairs({ ... }) do
        c.inventory.items[slot] = { inventory_type = 2, slot = slot, item_id = id, quantity = 3 }
    end
end
local function supply(c)
    c:write(
        "agent-supply.tsv",
        "2\t2120000\t6\t0\n"
            .. "2000002\t100\t0\t300\t0\t0\t0\n2000006\t100\t0\t0\t300\t0\t0\n"
            .. "2000016\t100\t0\t300\t0\t0\t0\n2000018\t100\t0\t0\t300\t0\t0\n"
            .. "2000005\t100\t0\t0\t0\t100\t100\n2001002\t100\t0\t0\t80\t0\t0\n"
    )
end
local function mage(c)
    c.character.job, c.character.level = 231, 72
    c.character.skills = { ["2001002"] = { level = 20 } }
    c.character.buffs_status, c.character.buffs = "ok", {}
    c:write("agent-condition.tsv", "1\t1\n2001002\t20\tx=80\tmpCon=12\ttime=600\n")
end

-- 物品入口忙时没有令牌。受理后即便回报同名原因，也不能凭 unknown 重放。
for _, outcome in ipairs({ "unknown", "denied", "dialog_sent", "dialog_denied" }) do
    local c = Client.new()
    local denied = outcome == "denied" or outcome == "dialog_denied"
    c:manage("potions")
    supply(c)
    stock(c, 2000002)
    c.character.hp, c.character.max_hp = 100, 400
    c:allow("use_item")
    if denied then c.deny.use_item = "transaction_input_busy" end
    c:start()
    local first = c:expect("use_item")
    if denied then
        assert(not first.token and first.denied == "transaction_input_busy")
        c.deny.use_item = nil
    elseif outcome == "dialog_sent" then
        c:dispatch(first)
    else
        c:feedback(first, { reason = "transaction_input_busy" })
    end
    c.character.hp = 10
    if outcome == "dialog_denied" or outcome == "dialog_sent" then
        -- 对话让主控提前撤槽；恢复后仍要区分原请求是否已派发。
        c.dialog.dialog_open = true
        c:wait(function() return c:read("state.json"):find("window_blocked") end)
        c.dialog.dialog_open = false
    end
    c:advance(2500)
    assert(c:count("use_item") == 1)
    if denied then
        local retry = c:expect("use_item", 2)
        assert(retry.token and retry.item_id == 2000002)
        c:dispatch(retry)
        c.inventory.items[1].quantity, c.character.hp = 2, 310
    end
    c:advance(5000)
    assert(c:count("use_item") == (denied and 2 or 1))
    assert(c:read("events.jsonl"):find(denied and '"status":"confirmed"' or "effect_unconfirmed"))
end

-- 红蓝同缺时先救命；等量优先奖励药，缺口更大时选足量药。只少药不算已恢复。
for _, full in ipairs({ 400, 900 }) do
    local c = Client.new()
    c:manage("potions")
    supply(c)
    stock(c, 2000002, 2000006, 2000016, 2000018, 2000005)
    local actor = c.character
    actor.hp, actor.mp, actor.max_hp, actor.max_mp = 100, 100, full, full
    c.inventory.checksums_valid = false
    c:start()
    c:advance(500)
    c.inventory.checksums_valid = true
    c:allow("use_item")
    local red = c:expect("use_item")
    assert(red.item_id == (full == 400 and 2000016 or 2000005))
    c:dispatch(red)
    c.inventory.items[full == 400 and 3 or 5].quantity = 2
    c:advance(500)
    assert(c:count("use_item") == 1 and not c:read("events.jsonl"):find('"status":"confirmed"'))
    actor.hp = full
    local blue = c:expect("use_item", 2)
    assert(blue.item_id == (full == 400 and 2000018 or 2000005))
    c:dispatch(blue)
    if full == 900 then
        -- 仅剩同一双恢复药时，突然低血不能以另一资源为由重放。
        c.inventory.items = { c.inventory.items[5] }
        actor.hp = 10
    end
    c:advance(3000)
    local reason = full == 900 and "hp_preempted" or "effect_unconfirmed"
    assert(c:count("use_item") == 2 and c:read("events.jsonl"):find(reason))
end

-- 三种需求同拍排队。补血已回升仍等扣药；轮到补蓝时只认换过的库存。
do
    local c = Client.new()
    c:manage("potions")
    supply(c)
    stock(c, 2000002, 2050004, 2000006)
    local actor = c.character
    actor.hp, actor.mp, actor.max_hp, actor.max_mp = 10, 10, 300, 300
    actor.buffs_status, actor.buffs = "ok", { { stat = "SEAL", disease = true } }
    c.inventory.checksums_valid = false
    c:start()
    c:advance(1100)
    local goals = assert(c:read("state.json"):match('"item_goals":(%b[])'))
    assert(goals:match('"id":"hp".-"id":"cleanse".-"id":"mp"') and goals:find("inventory_unavailable"))
    c.inventory.checksums_valid = true
    c:allow("use_item")
    local red = c:expect("use_item")
    assert(red.item_id == 2000002)
    c:dispatch(red)
    actor.hp = 300
    c:advance(1100)
    goals = assert(c:read("state.json"):match('"item_goals":(%b[])'))
    assert(c:count("use_item") == 1 and goals:find('"state":"running"') and goals:find("awaiting_effect"))
    c.inventory.items[1].quantity = 2
    local cure = c:expect("use_item", 2)
    assert(cure.item_id == 2050004)
    c:dispatch(cure)
    c.inventory.items[2].quantity, actor.buffs = 2, {}
    c.inventory.items[3].item_id = 2000018
    local blue = c:expect("use_item", 3)
    assert(blue.item_id == 2000018)
    c:dispatch(blue)
    c.inventory.items[3].quantity, actor.mp = 2, 300
    c:advance(1100)
    assert(c:count("use_item") == 3 and c:read("state.json"):find('"item_goals":%[%]'))
end

-- 红药、万能药都缺时允许补蓝；补齐库存时已自行解除的疾病不能触发旧目标。
do
    local c = Client.new()
    c:manage("potions")
    supply(c)
    stock(c, 2000006)
    local actor = c.character
    actor.hp, actor.mp, actor.max_hp, actor.max_mp = 10, 10, 300, 300
    actor.buffs_status, actor.buffs = "ok", { { stat = "POISON", disease = true } }
    c:allow("use_item")
    c:start()
    local blue = c:expect("use_item")
    assert(blue.item_id == 2000006)
    c:dispatch(blue)
    actor.mp, c.inventory.items[1].quantity = 300, 2
    c:advance(1100)
    assert(c:read("state.json"):find("no_usable_item"))
    actor.buffs = {}
    stock(c, 2050004, 2000002)
    local red = c:expect("use_item", 2)
    assert(red.item_id == 2000002)
    c:dispatch(red)
    actor.hp, c.inventory.items[2].quantity = 300, 2
    c:advance(1100)
    assert(c:count("use_item") == 2)
end

-- 万能药需要实际可治疾病；全部解除且用量落实才确认。增益药不降级覆盖未决的强药。
do
    local c = Client.new()
    c:manage("potions")
    stock(c, 2050004, 2002002, 2002003, 2022179)
    local actor = c.character
    actor.buffs_status = "ok"
    actor.buffs = { { stat = "SLOW", disease = false }, { stat = "STUN", disease = true } }
    c:start()
    c:advance(1000)
    c:allow("use_item")
    actor.buffs = { { stat = "POISON", disease = true }, { stat = "SEAL", disease = true } }
    local cure = c:expect("use_item")
    assert(cure.item_id == 2050004)
    c:dispatch(cure)
    c.inventory.items[1].quantity, actor.buffs[2] = 2, nil
    c:advance(500)
    assert(not c:read("events.jsonl"):find('"status":"confirmed"'))
    actor.buffs = {}
    c:advance(500)
    assert(c:read("events.jsonl"):find('"status":"confirmed"'))
    c:manage("buff_items")
    local high = c:expect("use_item", 2)
    assert(high.item_id == 2002003)
    c:dispatch(high)
    c.inventory.items[3].quantity = 2
    c:advance(3000)
    assert(c:count("use_item") == 2 and c:read("events.jsonl"):find("effect_unconfirmed"))
    actor.buffs = { { stat = "MATK", value = 10 } }
    c:advance(1000)
    assert(c:count("use_item") == 2)
    actor.buffs = {}
    assert(c:expect("use_item", 3).item_id == high.item_id)
end

-- 同号蓝药和魔法盾的拒绝冷却不能串用；技能未确认时低血仍能抢先吃药。
do
    local c = Client.new()
    c:manage("potions", "buffs")
    mage(c)
    supply(c)
    stock(c, 2001002, 2000002)
    local actor = c.character
    actor.buffs = { { stat = "MAGIC_GUARD", value = 90 } }
    c:start()
    c:advance(1000)
    c:allow("skill", "use_item")
    actor.buffs = {}
    local skill = c:expect("skill")
    assert(skill.skill_id == 2001002)
    c:reject(skill, "native_skill_rejected")
    actor.mp = 20
    local potion = c:expect("use_item")
    assert(potion.item_id == skill.skill_id)
    c:dispatch(potion)
    actor.mp, c.inventory.items[1].quantity = 100, 2
    c:advance(2000)
    assert(c:count("skill") == 1 and c:read("events.jsonl"):find("native_skill_rejected"))
    c:dispatch(c:expect("skill", 2))
    actor.mp, actor.hp = 88, 8
    local red = c:expect("use_item", 2, 500)
    assert(red.item_id == 2000002 and c:read("events.jsonl"):find("hp_preempted"))
    c:dispatch(red)
    c:manage("buffs")
    actor.hp, c.inventory.items[2].quantity = 300, 2
    c:advance(1000)
    assert(c:count("use_item") == 2 and c:read("state.json"):find('"status":"confirmed"'))
end

-- 疾风步未确认不能立即补放；冷却结束后可以再试，确认后仍需遵守冷却。
do
    local c = Client.new()
    c:manage("buffs")
    c.character.skills = { ["1002"] = { level = 3 } }
    c.character.buffs_status, c.character.buffs = "ok", {}
    c:write("agent-condition.tsv", "1\t1\n1002\t3\tmpCon=10\ttime=12\tcooltime=60\tspeed=20\n")
    c:allow("skill")
    c:start()
    local first = c:expect("skill")
    assert(first.skill_id == 1002)
    c:dispatch(first)
    c:advance(2500)
    c:tick(56000)
    assert(c:count("skill") == 1 and c:read("events.jsonl"):find("effect_unconfirmed"))
    c:dispatch(c:expect("skill", 2, 2500))
    c.character.buffs = { { stat = "SPEED", value = 20 } }
    c:advance(500)
    c.character.buffs = {}
    c:tick(20000)
    assert(c:count("skill") == 2 and c:read("events.jsonl"):find('"status":"confirmed"'))
end
