-- 满包时先卖再用新空格，确实装不下才关店扩格。交接不能重放已完成的买卖。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:write("agent-supply.tsv", table.concat({
    "3\t2120000\t2\t1",
    "2000002\t100\t0\t300\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "100\t11\t1\t2\t2000002\t2000003\t2",
    "ok\t10000\t1000000\t0\t0\t0\t1",
    "plain\t0\t2030000",
}, "\n") .. "\n")
c:manage("hunt", "restock")
c:allow("skill", "shop_trade")
c.world.map_id, c.world.facing = 100, "Right"
c.character.job, c.character.magic_origin_is_caster = 200, true
c.character.mesos, c.character.mesos_checksum_valid = 10000, true
c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
c.ui = { status = "ok", windows = {} }
c.scene.npcs = { { template_id = 11, object_id = 55, x = 10, y = 100 } }
c.scene.monsters = {
    {
        object_id = 7,
        template_id = 100100,
        x = 60,
        y = 100,
        active = true,
        can_fly = false,
        attack_rect = { left = 48, right = 72, top = 70, bottom = 100 },
    },
}
c.inventory.equipped = { { slot = -11, item_id = 1382004 } }
c.inventory.capacities = { ["2"] = 24 }
local items = c.inventory.items
for i = 1, 24 do
    items[i] = { inventory_type = 2, slot = i, item_id = 2049100, quantity = 1 }
end
items[1].item_id, items[1].quantity = 2000002, 100
items[2].item_id, items[2].quantity = 2000003, 100
items[24].item_id = 2030000
c:start(true)
c:advance(400)
c:command("hunt")
c:dispatch(c:expect("skill"))
for second = 1, 64 do
    if second == 5 then items[1].quantity = 96 end
    c:tick(1000)
end
local target = tonumber(c:read("state.json"):match('"hp_target":(%d+)'))
assert(target > 400)
c:manage("restock", "hunt", "sell_items", "cash", "expand")
local id = c:command("supply")
c.scene.monsters = {}
local function operation(kind)
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end)
    local session = c:session(c.id)
    local out = session.return_value
    assert(session.control_released and out.operation.kind == kind and out.resume.id == id, out.operation.kind)
    return out
end
local function resume(out, result)
    result.ok, result.map_id, result.scene_generation = true, 100, c.world.scene_generation
    out.previous_session, out.result = c.id, result
    c:write("agent-operation.request", "")
    c:start({ agent_maintenance = true, agent_resume = out, handoff_from = c.id })
end
local function open(ref)
    local header = c:wait(function()
        local value = c:read("agent-routes.request")
        return value ~= "" and value
    end)
    c:write("agent-routes.result", header .. "G\t100\nend\n")
    local out = operation("shop_open")
    c:write("agent-routes.request", "")
    local rows = { { index = 0, item_id = 2000002, unit_price = 1, raw_price = 1, bundle_quantity = 1 } }
    c.shop = {
        status = "ok",
        open = true,
        npc_id = 11,
        busy = false,
        buy_tab_index = 0,
        window = { instance_ref = ref },
        unavailable = {},
        buy_items = rows,
    }
    resume(
        out,
        { shop = { npc_id = 11, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = rows } }
    )
end
open("0x500:0xaa:0x0")
local sell = c:expect("shop_trade")
assert(sell.selling and sell.item_id == 2030000)
c:feedback(sell, { dispatched = true, shop_quote = 1, session_id = c.id })
items[24], c.character.mesos = nil, 10001
local buy = c:expect("shop_trade", 2)
assert(not buy.selling and buy.item_id == 2000002 and buy.count == 104)
c:feedback(buy, { dispatched = true, shop_quote = 1, session_id = c.id })
items[1].quantity, c.character.mesos = 100, 9897
items[24] = { inventory_type = 2, slot = 24, item_id = 2000002, quantity = 100 }
local close = operation("shop_close")
assert(close.resume.full_shop == "100:11" and not c:read("agent-expand.receipt.lua"))
c.shop.open = false
resume(close, {})
local expand = operation("expand")
assert(expand.operation.capacity == 24 and expand.resume.expand_attempted and c:read("agent-expand.receipt.lua"))
c.inventory.capacities["2"], c.world.scene_generation = 32, 2
resume(expand, { status = "expanded", capacity_after = 32, price = 6800 })
c:wait(function() return not c:read("agent-expand.receipt.lua") end)
assert(c:read("agent-expand.last.lua"))
open("0x501:0xab:0x0")
local rest = c:expect("shop_trade", 3)
assert(not rest.selling and rest.item_id == 2000002 and rest.count + 200 > 400 and rest.count + 200 <= 480)
c:feedback(rest, { dispatched = true, shop_quote = 1, session_id = c.id })
c.character.mesos = c.character.mesos - rest.count
for i = 1, rest.count, 100 do
    items[#items + 1] =
        { inventory_type = 2, slot = #items + 1, item_id = 2000002, quantity = math.min(100, rest.count - i + 1) }
end
close = operation("shop_close")
assert(close.resume.sold_slots == 1 and not c:read("agent-trade.receipt.lua"))
c.shop.open = false
resume(close, {})
c:advance(1200)
local report = c:read("state.json")
assert(tonumber(report:match('"hp_target":(%d+)')) == 200 + rest.count, report)
assert(report:find('"hunt_minutes":120') and c:count("shop_trade") == 3, report)
