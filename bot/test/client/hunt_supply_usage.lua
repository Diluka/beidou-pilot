-- 弓手在场一分钟：按物品编号统计消耗，自动补给跨两批换书、开店交接。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:write("agent-supply.tsv", table.concat({
    "3\t2120000\t6\t1",
    "2000006\t100\t0\t0\t300\t0\t0",
    "2000002\t100\t0\t300\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "2000016\t100\t0\t300\t0\t0\t0",
    "2000018\t100\t0\t0\t150\t0\t0",
    "2060000\t2000\t0\t0\t0\t0\t0",
    "100\t11\t1\t3\t2000002\t2000003\t2060000\t2",
    "ok\t42\t100000\t0\t0\t0\t0",
}, "\n") .. "\n")
c:manage("hunt", "restock", "manuals")
c:allow("skill", "shop_trade")
c.world.map_id, c.world.facing, c.attack_terrain = 100, "Right", true
c.character.on_rope = false
c.character.movement = { max_speed = 125, max_jump_height = 77 }
c.character.job, c.character.mesos, c.character.mesos_checksum_valid = 300, 1000000, true
c.character.attack_profile = { family = "bow", weapon_id = 1452051, action_set = 3, move_action = 4 }
c.character.skills = {
    ["3001005"] = { level = 10, resource = { mpCon = 12, damage = 100, bulletCount = 2 } },
    ["3000002"] = { level = 8 },
}
c.ui = { status = "ok", windows = {} }
c.inventory.capacities = { ["2"] = 64, ["4"] = 24, ["5"] = 24 }
c.inventory.equipped = { { slot = -11, item_id = 1452051 } }
local items = {
    { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 34 },
    { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 45 },
    { inventory_type = 2, slot = 3, item_id = 2060000, quantity = 500 },
    { inventory_type = 2, slot = 4, item_id = 2430033, quantity = 75 },
    { inventory_type = 2, slot = 5, item_id = 2430033, quantity = 75 },
}
c.inventory.items = items
c.scene.npcs = { { template_id = 11, object_id = 55, x = 10, y = 100 } }
c.scene.monsters = {
    {
        object_id = 7,
        template_id = 100100,
        x = 150,
        y = 100,
        active = true,
        can_fly = false,
        attack_rect = { left = 138, right = 162, top = 70, bottom = 100 },
    },
}
local nav = c.terrain.navigation
nav.terrain_left, nav.terrain_right, nav.walls, nav.ropes = -900, 900, {}, {}
nav.platforms =
    { { index = 1, left = -900, right = 900, open_left = true, open_right = true, segments = { -900, 900, 100, 100 } } }
for k in pairs(nav.candidates) do
    nav.candidates[k] = {}
end
c:start(true)
c:advance(500)
local hunt = c:command("hunt")
local attack = c:expect("skill")
assert(attack.skill_id == 3001005)
c:dispatch(attack)
for second = 1, 58 do
    if second == 5 then
        items[1].quantity, items[2].quantity, items[3].quantity = 23, 42, 480
        -- 同一拍捡到异号蓝药，下一拍捡回同号红药。蓝药合计没变，仍然消耗了三瓶。
        items[6] = { inventory_type = 2, slot = 6, item_id = 2000006, quantity = 3 }
    elseif second == 6 then
        items[1].quantity = 25
    end
    c:tick(1000)
end
local cold = c:read("state.json")
assert(cold:find('"ammo_target":8000') and not cold:find('"hunt_seconds"'), cold)
assert(not c:read("agent-routes.request") and not c:read("agent-operation.request"))
-- 25 瓶仍高于冷启动警戒线，只有动态警戒线升到约 65 才会自动补给。
local monsters = c.scene.monsters
c.scene.monsters = {}
local function operation(kind)
    c:wait(function() return c:read("agent-operation.request") == c.id .. "\n" end, 5000)
    local session = c:session(c.id)
    local result = session.return_value
    assert(session.control_released and result.operation.kind == kind, result.operation.kind)
    assert(result.resume.auto and result.resume.previous.request_id == hunt)
    return result
end
local function resume(request, result)
    result.ok, result.map_id, result.scene_generation = true, c.world.map_id, c.world.scene_generation
    request.previous_session, request.result = c.id, result
    c:write("agent-operation.request", "")
    c:start({ agent_maintenance = true, agent_resume = request, handoff_from = c.id })
end

-- 兑换与商店到账都先填同号旧堆，再找对应栏空格（包括扣书腾出的格子）。
local function receive(id, quantity)
    local tab, stack = math.floor(id / 1000000), id == 2060000 and 2000 or 100
    local occupied = {}
    for _, row in ipairs(items) do
        if row.inventory_type == tab then occupied[row.slot] = true end
        if row.item_id == id then
            local added = math.min(stack - row.quantity, quantity)
            row.quantity, quantity = row.quantity + added, quantity - added
        end
    end
    for slot = 1, c.inventory.capacities[tostring(tab)] do
        if quantity == 0 then return end
        if not occupied[slot] then
            local count = math.min(quantity, stack)
            items[#items + 1] = { inventory_type = tab, slot = slot, item_id = id, quantity = count }
            quantity = quantity - count
        end
    end
    assert(quantity == 0, id)
end

local function redeem(request)
    assert(not c:read("agent-routes.request"))
    local count = request.operation.count
    local left = count
    while left > 0 do
        local books = items[4]
        assert(books.item_id == 2430033)
        local used = math.min(books.quantity, left)
        books.quantity, left = books.quantity - used, left - used
        if books.quantity == 0 then table.remove(items, 4) end
    end
    receive(2000016, count * 10)
    receive(2000018, count * 10)
    receive(2050004, count)
    receive(4006001, count * 2)
    receive(5451000, count)
    c.character.mesos = c.character.mesos + count * 1000
    resume(request, { status = "redeemed", count = count })
end

local first = operation("redeem")
assert(
    first.operation.count == 100,
    ("库存和空间充足，首批实际换了 %d 本"):format(first.operation.count)
)
redeem(first)
-- 首批确认后普通红药又少了 10 瓶。补给途中不计入狩猎消耗，但尾批必须多换一本。
items[1].quantity = 15
local tail = operation("redeem")
assert(tail.operation.count > 0 and tail.operation.count < 50, tail.operation.count)
redeem(tail)
local route = c:wait(function() return c:read("agent-routes.request") end)
assert(not c:read("agent-redeem.receipt.lua"))
c:advance(1200)
local report = c:read("state.json"):match('"maintenance":(%b{})')
local seconds = tonumber(report:match('"hunt_seconds":([%d.]+)'))
assert(seconds and seconds >= 60 and seconds < 63, report)
local hp, mp, ammo = math.ceil(11 * 7200 / seconds), math.ceil(3 * 7200 / seconds), math.ceil(20 * 7200 / seconds)
local expected = math.ceil((hp - 15 - 1000) / 10)
assert(tail.operation.count == expected, ("尾批应换 %d 本，实际 %d 本"):format(expected, tail.operation.count))
assert(items[4].item_id == 2430033 and items[4].quantity == 50 - expected)
assert(tonumber(report:match('"hp_target":(%d+)')) == hp, report)
assert(tonumber(report:match('"mp_target":(%d+)')) == mp, report)
assert(tonumber(report:match('"ammo_target":(%d+)')) == ammo, report)
assert(tonumber(report:match('"hp_low":(%d+)')) == math.ceil(hp / 20), report)
assert(tonumber(report:match('"mp_low":(%d+)')) == 20, report)
c:write("agent-routes.result", route .. "G\t100\nend\n")
local open = operation("shop_open")
local ref = "0x500:0xaa:0x0"
local rows = {
    { index = 0, item_id = 2000002, unit_price = 300, raw_price = 300, bundle_quantity = 1 },
    { index = 1, item_id = 2000003, unit_price = 200, raw_price = 200, bundle_quantity = 1 },
    { index = 2, item_id = 2060000, unit_price = 1, raw_price = 1, bundle_quantity = 1 },
}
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
    open,
    { shop = { npc_id = 11, open = true, busy = false, buy_tab_index = 0, window_ref = ref, buy_items = rows } }
)
-- 两批兑换已补足红蓝药，商店只能买箭，允许交易按上限拆单。
local remaining = ammo - 480
local index = 1
while true do
    c:wait(function() return c:count("shop_trade") == index or c:read("agent-operation.request") == c.id .. "\n" end)
    if c:count("shop_trade") < index then break end
    local buy = c.calls.shop_trade[index]
    local id, quantity = buy.item_id, buy.count
    assert(not buy.selling and id == 2060000 and quantity > 0 and quantity <= remaining, id)
    remaining = remaining - quantity
    index = index + 1
    c:feedback(buy, { dispatched = true, shop_quote = buy.price, session_id = c.id })
    c.character.mesos = c.character.mesos - buy.price * quantity
    receive(id, quantity)
end
local close = operation("shop_close")
assert(remaining == 0, ("关店时还缺 %d 支箭"):format(remaining))
c.shop.open = false
local attacks = c:count("skill")
c.scene.monsters = monsters
resume(close, {})
assert(c:expect("skill", attacks + 1).skill_id == attack.skill_id)
