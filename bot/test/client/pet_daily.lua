-- 同拍有指导书、两栏错药和饥饿需求。每次交接后按实收、实穿和当前药栏重新判定。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local wake = "agent-operation.request"
local c = Client.new()
c:manage("pet", "potions", "manuals")
c.ui = { status = "ok", windows = {} }
c.character.mesos, c.character.mesos_checksum_valid = 1000, true
c.inventory.capacities, c.inventory.equipped = { ["1"] = 24, ["2"] = 24, ["4"] = 24, ["5"] = 24 }, {}
c:write("agent-supply.tsv", table.concat({
    "2\t2120000\t5\t0",
    "2000002\t100\t0\t300\t0\t0\t0",
    "2000003\t100\t0\t0\t150\t0\t0",
    "2000016\t100\t0\t300\t0\t0\t0",
    "2000018\t100\t0\t0\t300\t0\t0",
    "2120000\t200\t0\t0\t0\t0\t0",
}, "\n") .. "\n")
local pet = {
    character_id = c.character.id,
    generation = 6,
    active_count = 1,
    inventory_complete = true,
    pets = { { item_id = 5000041, instance = "4", slot = 1, active = true, fullness = 69 } },
    equipment = { ["24"] = 1812002, ["25"] = 1812003 },
    hp_item = 0,
    mp_item = 0,
}
c.character.pet_care = pet
local bag = {
    { inventory_type = 5, slot = 1, item_id = 5000041 },
    { inventory_type = 2, slot = 1, item_id = 2000002, quantity = 100 },
    { inventory_type = 2, slot = 2, item_id = 2000003, quantity = 100 },
    { inventory_type = 2, slot = 3, item_id = 2120000, quantity = 10 },
    { inventory_type = 2, slot = 4, item_id = 2430033, quantity = 1 },
}
c.inventory.items = bag

local function handoff(kind)
    c:wait(function() return c:read(wake) == c.id .. "\n" end, 12000)
    local h = c:session(c.id).return_value
    assert(h.operation.kind == kind, h.operation.kind)
    c:write(wake, "")
    h.previous_session = c.id
    h.result = { ok = true, map_id = c.world.map_id, scene_generation = c.world.scene_generation }
    return h
end

c:start(true)
local fill = handoff("pet_fill")
assert(fill.operation.buy == 0)
pet.generation, c.world.scene_generation = 7, 2
fill.result.status, fill.result.scene_generation, fill.result.character_id = "partial", 2, c.character.id
fill.result.pet_id, fill.result.instance = 5000041, 4
fill.result.withdrawn, fill.result.purchased, fill.result.spent = 0, 0, 0
c:start({ agent_maintenance = true, agent_resume = fill, handoff_from = c.id })
local books = handoff("redeem")
assert(books.operation.count == 1)
books.result.status, books.result.count = "redeemed", 1
bag[5] = { inventory_type = 2, slot = 8, item_id = 2000016, quantity = 10 }
bag[6] = { inventory_type = 2, slot = 9, item_id = 2000018, quantity = 10 }
c:start({ agent_maintenance = true, agent_resume = books, handoff_from = c.id })
local hp = handoff("pet_hp")
assert(hp.operation.item_id == 2000016 and hp.operation.slot == 8 and hp.operation.previous == 0)
-- 宿主说已绑，客户端仍未读到，不能在另一栏交接后重放。
hp.result.status, hp.result.column, hp.result.instance = "bound", "hp", 4
bag[6].slot = 12
c:start({ agent_maintenance = true, agent_resume = hp, handoff_from = c.id })
local mp = handoff("pet_mp")
assert(mp.operation.item_id == 2000018 and mp.operation.slot == 12 and mp.operation.previous == 0)
mp.result.status, mp.result.column, mp.result.instance = "bound", "mp", 4
pet.mp_item = 2000018
c:allow("use_item")
c:start({ agent_maintenance = true, agent_resume = mp, handoff_from = c.id })
local food = c:expect("use_item", 1, 12000)
assert(food.item_id == 2120000)
c:dispatch(food)
-- 只见饱满度上升，未见食品减少，这一代原宠不可重试。
pet.pets[1].fullness = 70
c:advance(5000)
local event = assert(c:read("events.jsonl"):match('[^\n]*"type":"agent/feed"[^\n]*'))
assert(event:find('"status":"unconfirmed"'), event)
pet.pets[1].fullness = 69
c:advance(11000)
assert(c:count("use_item") == 1 and c:read(wake) == "")

-- 新一代宠物也要重新取得授权。只开宠物时可以喂食，但不能配置已经清空的蓝药栏。
c:manage("potions")
pet.generation = 8
c:advance(11000)
assert(c:count("use_item") == 1 and c:read(wake) == "")
c:manage("pet")
pet.mp_item = 0
local next_food = c:expect("use_item", 2, 12000)
assert(next_food.item_id == 2120000)
c:dispatch(next_food)
bag[4].quantity, pet.pets[1].fullness = 9, 70
c:advance(11000)
assert(c:count("use_item") == 2 and c:read(wake) == "")
assert(c:read("events.jsonl"):find('"status":"fed"'))
