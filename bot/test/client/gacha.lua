-- 正式主控邮箱、原生终态交接与单次 GUI 回执；无清包、补药或自动托管授权。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local id = ("e"):rep(32)
local result = "queue/move-results/" .. id
local receipt = "agent-gacha.receipt.lua"
local wake = "agent-operation.request"
local function start(count, tickets, pool, full)
    local c = Client.new()
    c:manage()
    c.inventory.capacities = { ["1"] = 24, ["2"] = 24, ["3"] = 24, ["4"] = 24, ["5"] = 96 }
    if full then
        c.inventory.capacities[tostring(full)] = 1
        c.inventory.items[1] = { inventory_type = full, slot = 1, item_id = full * 1000000 + 1, quantity = 1 }
    end
    if tickets > 0 then
        c.inventory.items[#c.inventory.items + 1] =
            { inventory_type = 5, slot = 3, item_id = 5451000, quantity = tickets }
    end
    c:start(true)
    c:advance(300)
    c:command("gacha", {
        id = id,
        source = "web",
        session_id = c.id,
        character_id = 42,
        count = count,
        pool = pool or 1,
        ttl = 30,
        created_ms = os.time() * 1000,
    })
    return c
end
local function single(c, expected, mode)
    c:wait(function() return c:read(wake) == c.id .. "\n" end)
    local session = c:session(c.id)
    local h = session.return_value
    assert(h.done and h.command_handoff and session.control_released and h.operation.kind == "gacha")
    assert(h.operation.pool == 10 and h.resume.drawn == expected - 1 and h.resume.id == id)
    local n = c.inventory.items[1].quantity
    assert(h.resume.tickets_before == n and c:read(receipt))
    c:write(wake, "")
    h.previous_session = c.id
    h.result = {
        ok = true,
        status = "drawn",
        map_id = c.world.map_id,
        scene_generation = c.world.scene_generation,
        remaining = n - 1,
        tickets_before = n,
        item_id = 2044901,
        quantity = 1,
    }
    if mode == "unknown" or mode == "rejected" then
        h.result.status, h.result.ok, h.result.reason = mode, false, "gacha_layout_changed"
        h.result.workflow = { step = "ticket_draw", attempts = 0, reason = h.result.reason }
    elseif mode ~= "unchanged" then
        c.inventory.items[2] = { inventory_type = 2, slot = 4, item_id = 2044901, quantity = expected }
        if n == 1 then
            table.remove(c.inventory.items, 1)
        else
            c.inventory.items[1].quantity = n - 1
        end
    end
    if mode == "stop" then
        c:command(
            "stop",
            { source = "web", ttl = 30, created_ms = os.time() * 1000, session_id = c.id, character_id = 42 }
        )
    end
    if mode == "unidentified" then
        h.result.item_id, h.result.quantity = nil, nil
    end
    if mode == "debit_unknown" then
        h.result.status, h.result.ok, h.result.reason = "unknown", false, "gacha_layout_changed"
    end
    if mode == "expired" then h.resume.expires_ms = 1 end
    c:start({ agent_maintenance = true, agent_resume = h, handoff_from = c.id })
end
local function verify(c, status, drawn)
    local text = c:wait(function() return c:read(result) end)
    assert(text:find('"status":"' .. status .. '"') and text:find('"drawn":' .. drawn .. ","), text)
    c:advance(500)
    assert(c:read(wake) ~= (c.id .. "\n") and not c:read("agent-routes.request"))
end
for _, count in ipairs({ 0, 101, 1.5 }) do
    local c = start(count, 3)
    c:advance(600)
    assert(c:read("queue/rejected/" .. id) == "rejected=invalid_gacha_count\n" and not c:read(wake))
end
do
    local c = start(2, 2, 10)
    c.shop = { open = true }
    c:advance(600)
    assert(c:read("queue/rejected/" .. id) == "rejected=window_blocked\n")
    local events = c:read("events.jsonl")
    assert(events:find('"type":"agent/command_rejected"') and events:find('"reason":"window_blocked"'))
    assert(events:find('"request_id":"' .. id .. '"') and events:find('"kind":"gacha"'))
    c.shop.open = false
    c:advance(600)
    assert(not c:read(wake) and not c:read(receipt))
end
for _, match in ipairs({ true, false }) do
    local c = start(2, 2, 10)
    c:wait(function() return c:read(wake) == c.id .. "\n" end)
    local original = c:session(c.id).return_value.resume
    c:write(wake, "")
    if not match then original.pool = 9 end
    c:start({
        agent_maintenance = true,
        handoff_from = c.id,
        handoff_idle = "gacha_rejected",
        gacha_rejected = original,
    })
    c:advance(300)
    assert((c:read(receipt) == nil) == match and c:read(wake) == "")
end
verify(start(3, 0), "insufficient_tickets", 0)
do
    local c = start(2, 2, 10)
    single(c, 1, "unidentified")
    single(c, 2)
    verify(c, "completed", 2)
    assert(c:read(result):find('"unidentified":1') and c:read(result):find('"prizes":"2044901;"'))
    assert(not c:read(receipt))
end
-- 移过远程画面后点抽奖，以及抽奖期间移动鼠标，都不应取消显式委派。
do
    local c = start(2, 51, 10)
    for i = 1, 2 do
        c:write("remote-input", tostring(os.time()))
        single(c, i)
    end
    verify(c, "completed", 2)
    assert(c.inventory.items[1].quantity == 49 and not c:read(receipt))
end
for kind = 1, 4 do
    verify(start(3, 3, 1, kind), "inventory_full", 0)
end
for _, case in ipairs({ { 1, 3, "completed" }, { 3, 2, "insufficient_tickets" }, { 100, 100, "completed" } }) do
    local c = start(case[1], case[2], 10)
    local n = math.min(case[1], case[2])
    for i = 1, n do
        single(c, i)
    end
    verify(c, case[3], n)
    assert(not c:read(receipt))
end
for _, mode in ipairs({ "unknown", "unchanged", "stop", "rejected", "expired" }) do
    local c = start(3, 3, 10)
    single(c, 1, mode)
    if mode == "stop" then
        verify(c, "cancelled", 1)
    elseif mode == "expired" then
        verify(c, "gacha_expired", 1)
    elseif mode == "rejected" then
        verify(c, "gacha_layout_changed", 0)
    else
        verify(c, "gacha_unconfirmed", 0)
        assert(c:read(receipt))
        local nextid = c:command("gacha", {
            id = ("d"):rep(32),
            source = "web",
            session_id = c.id,
            character_id = 42,
            count = 1,
            pool = 1,
            ttl = 30,
            created_ms = os.time() * 1000,
        })
        c:advance(400)
        assert(c:read("queue/rejected/" .. nextid) == "rejected=gacha_unconfirmed\n" and not c:read(receipt .. ".tmp"))
    end
    if mode == "unknown" or mode == "rejected" then
        local workflow = '"workflow":{"attempts":0,"reason":"gacha_layout_changed","step":"ticket_draw"}'
        assert(c:read(result):find(workflow, 1, true))
        assert(c:read("events.jsonl"):find(workflow, 1, true))
    end
end

-- 宿主状态未确认但券确实减少，仍按扣券确认本张并继续。
do
    local c = start(2, 2, 10)
    single(c, 1, "debit_unknown")
    single(c, 2)
    verify(c, "completed", 2)
    assert(not c:read(receipt))
end
