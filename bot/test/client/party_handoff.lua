local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")

local function say(c, sender, text)
    c.inbox = { { channel = "party", sender = sender, text = text, id = "m" .. c.now, created_ms = c.now } }
    c:advance(300)
end

local function exchange()
    local c = kpq.enter()
    local worker = kpq.page(c, "收集与战士首次转职所需最低等级相同数量的通行证。")
    kpq.stock(c, 10)
    assert(c:expect("party").text == "证书收齐了，我继续帮忙。")
    say(c, "队友", "证书收齐了，我继续帮忙。")
    kpq.page(c, "这是正确的答案！为此，你刚刚获得了一个通行证。")
    c.character.drop_gate_open = false
    c.inventory.items = { { inventory_type = 4, slot = 3, item_id = 4001008, quantity = 1, drop_ref = "pass" } }
    c:advance(500)
    assert(c:count("drop_item") == 0 and c:session(worker).return_reason.phase == "wait_pass")
    return c, worker
end

local c, worker = exchange()
c.scene.players[2].x = 476
c.scene.drops = { { object_id = 92, item_id = 4001008, landed = true, x = 540, y = 111 } }
c.character.drop_gate_open = true
local pass = c:expect("drop_item")
assert(pass.count == 1 and pass.ref == "pass" and pass.session_id == worker and #c.held == 0)
c:dispatch(pass)
c:advance(1000)
assert(c:count("party") == 1)
c.inventory.items = {}
assert(c:expect("party", 2).text == "我在克鲁特旁丢下了1张通行许可证。")
c:advance(1000)
assert(c:count("drop_item") == 1 and c:session(worker).return_reason.phase == "wait_clear")
c:cancel(worker)
c:advance(1500)
local resumed = assert(c:session("lib.kpq.run"))
assert(resumed.id ~= worker and resumed.return_reason.phase == "wait_clear")
assert(c:count("drop_item") == 1 and c:count("npc_talk") == 2)

-- 自动带队通知晚于换证：补报本人库存；他人点名、上一位未交、地上有物均不能放行。
local function invited()
    local client, id = exchange()
    say(client, "队长", "这局废都我来自动带队，大家按题收集证书。")
    assert(client:expect("party", 2).text == "我已到克鲁特身边，带了1张通行许可证。")
    client.character.drop_gate_open = true
    say(client, "队长", "我已到克鲁特身边，带了0张通行许可证。")
    say(client, "队友", "我已到克鲁特身边，带了1张通行许可证。")
    say(client, "队友", "Bot，请把通行许可证交给我。")
    say(client, "队长", "Bot，请把通行许可证交给我。")
    assert(client:count("drop_item") == 0)
    client.scene.drops = { { object_id = 92, item_id = 4001008, landed = true, x = 540, y = 111 } }
    say(client, "队友", "通行许可证已经由队长捡起。")
    assert(client:count("drop_item") == 0)
    client.scene.drops = {}
    client:dispatch(client:expect("drop_item"))
    client.inventory.items = {}
    client.scene.drops = { { object_id = 93, item_id = 4001008, landed = false, x = 540, y = 111 } }
    client:advance(500)
    assert(client:count("party") == 2)
    client.scene.drops[1].landed = true
    assert(client:expect("party", 3).text == "通行许可证已落地，队长请捡第93号物品。")
    return client, id
end

for _, pet in ipairs({ false, true }) do
    c, worker = invited()
    c.scene.drops = {}
    c.scene.party_events.pickups = { { seq = 1, character_id = 71, object_id = 92, pet = false } }
    c:advance(1000)
    assert(c:count("party") == 3 and c:session(worker).return_reason.phase == "confirm_pass")
    c.scene.party_events.pickups[2] = { seq = 2, character_id = 71, object_id = 93, pet = pet }
    c:advance(1000)
    if pet then
        c:expect_failure(worker, "handoff_wrong_picker")
    else
        assert(c:expect("party", 4).text == "通行许可证已经由队长捡起。")
        assert(c:session(worker).return_reason.phase == "wait_clear")
    end
    assert(c:count("drop_item") == 1 and c:count("pickup") == 0)
end
