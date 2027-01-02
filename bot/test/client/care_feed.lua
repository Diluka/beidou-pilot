-- 喂食结果只看饱满度或食品数量；换图不应把已经发生的效果判成未确认。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

local function fixture()
    local c = Client.new()
    c:manage("pet")
    c.ui = { status = "ok", windows = {} }
    c.inventory.capacities, c.inventory.equipped = { ["1"] = 24, ["2"] = 24, ["4"] = 24, ["5"] = 24 }, {}
    c:write("agent-supply.tsv", table.concat({
        "2\t2120000\t5\t0",
        "2000002\t100\t0\t300\t0\t0\t0",
        "2000003\t100\t0\t0\t150\t0\t0",
        "2000016\t100\t0\t300\t0\t0\t0",
        "2000018\t100\t0\t0\t300\t0\t0",
        "2120000\t200\t0\t0\t0\t0\t0",
    }, "\n") .. "\n")
    c.character.pet_care = {
        character_id = c.character.id,
        generation = 6,
        active_count = 1,
        inventory_complete = true,
        pets = { { item_id = 5000041, instance = "4", slot = 1, active = true, fullness = 69 } },
        equipment = {
            ["1"] = 1812000,
            ["2"] = 1812001,
            ["3"] = 1812002,
            ["4"] = 1812003,
            ["5"] = 1812004,
            ["6"] = 1812005,
            ["7"] = 1812006,
            ["8"] = 1812007,
            ["9"] = 1802053,
        },
        hp_item = 0,
        mp_item = 0,
    }
    c.inventory.items = {
        { inventory_type = 5, slot = 1, item_id = 5000041 },
        { inventory_type = 2, slot = 1, item_id = 2120000, quantity = 10 },
    }
    c:start(true)
    return c
end

local function feed(c)
    c:allow("use_item")
    local call = c:expect("use_item", 1, 12000)
    assert(call.item_id == 2120000)
    c:dispatch(call)
    return call
end

-- 饱满度上升即可确认，不要求食品同时减少。
do
    local c = fixture()
    feed(c)
    c.character.pet_care.pets[1].fullness = 70
    c:advance(500)
    local events = c:read("events.jsonl")
    assert(events:find('"type":"agent/feed"') and events:find('"status":"fed"'))
end

-- 食品减少即可确认，不要求饱满度同时上升；换图不改变这个结论。
do
    local c = fixture()
    feed(c)
    c:enter(c.world.map_id, 20, 100)
    c.inventory.items[2].quantity = 9
    c:advance(500)
    local events = c:read("events.jsonl")
    assert(events:find('"type":"agent/feed"') and events:find('"status":"fed"'))
end
