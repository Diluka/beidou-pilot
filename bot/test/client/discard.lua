-- 正式主控的补给丢物：以原槽和同号总数确认，不推断一次受理就是清包成功。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local receipt = "agent-trade.receipt.lua"

local function fixture(job, flags, allowed)
    local c = Client.new()
    c.character.job, c.character.mesos, c.character.mesos_checksum_valid = job, 0, true
    c.inventory.capacities, c.inventory.equipped = { ["2"] = 24 }, {}
    c.inventory.items = {
        { inventory_type = 2, slot = 1, item_id = 2000001, quantity = 400 },
        { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 400 },
        { inventory_type = 2, slot = 3, item_id = 2340000, quantity = 2 },
        { inventory_type = 2, slot = 4, item_id = 2022282, quantity = 2, drop_ref = "physical" },
        { inventory_type = 2, slot = 5, item_id = 2022283, quantity = 3, drop_ref = "magic" },
        { inventory_type = 2, slot = 6, item_id = 2022284, quantity = 4, drop_ref = "utility" },
    }
    c.shop = { open = false }
    c.dialog.dialog_open = nil -- 原版无对话时只有聚焦、登记、脚本三个具体信号。
    c:manage("restock", "sell_items")
    c:write("agent-supply.tsv", table.concat({
        "3\t2120000\t2\t1",
        "2000001\t100\t0\t400\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "103000000\t11\t1\t2\t2000001\t2000003\t2",
        "ok\t42\t100000\t0\t0\t0\t3" .. (allowed or ""),
        "2022282\t16\tstat=1",
        "2022283\t" .. (flags or "16\tstat=1"),
        "2022284\t16\tbuff=1",
    }, "\n") .. "\n")
    return c
end

local function supply(c)
    c:start(true)
    c:advance(300)
    c:command("supply")
end

for _, job in ipairs({ 100, 212 }) do
    local c = fixture(job)
    c:allow("drop_item")
    supply(c)
    local call = c:expect("drop_item")
    assert(call.ref == (job == 100 and "magic" or "physical") and call.count == (job == 100 and 3 or 2))
    assert(c:read(receipt))
    c:dispatch(call)
    local closed = c.dialog
    if job == 100 then
        c.dialog = {
            dialog_open = true,
            npc_id = 9900001,
            dialog_address = "0xAA",
            focused_talk_dialog_open = true,
            focused_window = { address = "0xAA", type_name = "CUITalk" },
            buttons = { { control_id = 2, game_x = 385, game_y = 437 } },
        }
    end
    c:advance(600)
    assert(c:count("drop_item") == 1 and c:read(receipt))
    table.remove(c.inventory.items, job == 100 and 5 or 4)
    c:wait(function() return not c:read(receipt) end)
    if job == 100 then
        c:allow("npc_reply")
        local close = c:expect("npc_reply")
        assert(close.action == "close" and close.npc_id == 9900001)
        c:dispatch(close)
        c.dialog = closed
    end
    c:advance(1500)
    assert(c:count("drop_item") == 1 and c:read("events.jsonl"):find('"status":"discarded"'))
end

-- 只允许清包、只余三格也能触发；回执前关闭授权，先确认原笔，不再丢下一格。
do
    local c = fixture(300)
    c.character.mesos_checksum_valid = false -- 弃物只看原槽和同号总量。
    c.inventory.capacities["2"] = 10
    c.inventory.items[7] = { inventory_type = 2, slot = 7, item_id = 2022283, quantity = 1, drop_ref = "small" }
    c:manage("sell_items")
    c:allow("drop_item")
    c:start(true)
    local call = c:expect("drop_item")
    assert(call.ref == "magic" and call.count == 3)
    c:manage()
    c:dispatch(call)
    table.remove(c.inventory.items, 5)
    c:wait(function() return not c:read(receipt) end)
    c:advance(1500)
    assert(c:count("drop_item") == 1 and c:read("events.jsonl"):find('"discarded":3'))
end

for _, fault in ipairs({ "slot", "total", "timeout", "cancel", "reject", "scene" }) do
    local c = fixture(300)
    c.inventory.items[7] = { inventory_type = 2, slot = 7, item_id = 2022283, quantity = 1, drop_ref = "small" }
    c:allow("drop_item")
    supply(c)
    local call = c:expect("drop_item")
    assert(call.ref == "magic" and call.count == 3)
    if fault == "reject" then
        c:reject(call, "drop_native_gate_closed")
        c:advance(1500)
        assert(not c:read(receipt) and c:count("drop_item") == 1)
    else
        c:dispatch(call)
        if fault == "cancel" then
            c:cancel()
            c:advance(500)
            assert(c:session(c.id).control_released)
            supply(c)
        elseif fault == "scene" then
            c:enter(c.world.map_id, 10, 100)
        elseif fault == "slot" then
            c.inventory.items[5].quantity = 1
            table.remove(c.inventory.items, 7)
        elseif fault == "total" then
            table.remove(c.inventory.items, 5)
            c.inventory.items[6].quantity = 2
        end
        c:advance(7500)
        assert(
            c:read(receipt) and c:count("drop_item") == 1 and not c:read("events.jsonl"):find('"status":"discarded"')
        )
    end
end

for _, forbid in ipairs({
    function(c) c:manage("restock") end,
    function(c) c.scene.players = { { character_id = 23, x = 20, y = 100 } } end,
    function(c) c.scene.players_complete = false end,
    function(c) c.scene.monsters = { { object_id = 7, active = true, x = 50, y = 100 } } end,
    function(c) c.character.on_ground = false end,
    function(c) c.character.drop_gate_open = false end,
    function(c) c.character.physics.velocity.x = 10 end,
    function(c) c.shop.open = true end,
    function(c) c.dialog.focused_talk_dialog_open = true end,
    function(c) c.dialog.registered_talk_dialog_open = nil end,
    function(c) c.character.job = 0 end,
    function(c) c.inventory.items[5].quantity = nil end,
    function(c) c:write(receipt, "return {session='prior'}") end,
}) do
    local c = fixture(300)
    forbid(c)
    supply(c)
    c:advance(1500)
end
for _, flags in ipairs({ "17\tstat=1", "24\tstat=1", "16", "16\tother=1", "0\tstat=1" }) do
    local c = fixture(300, flags)
    supply(c)
    c:advance(1500)
end
local limited = fixture(300, nil, "\t2022282")
supply(limited)
limited:advance(1500)
