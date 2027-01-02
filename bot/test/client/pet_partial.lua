-- 已出战雪娃娃仅有磁铁，关闭点券与购宠授权，仍应交接已有实物，不能按整套报告。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("pet", "potions")
c.ui = { status = "ok", windows = {} }
c.character.mesos, c.character.mesos_checksum_valid = 1000, true
c.inventory.capacities, c.inventory.equipped = { ["1"] = 24, ["2"] = 24, ["4"] = 24, ["5"] = 24 }, {}
c:write("agent-supply.tsv", "2\t2120000\t2\t0\n2000016\t100\t0\t300\t0\t0\t0\n2000018\t100\t0\t0\t300\t0\t0\n")
c.character.pet_care = {
    character_id = c.character.id,
    generation = 6,
    active_count = 1,
    inventory_complete = true,
    pets = { { item_id = 5000041, instance = "4", slot = 1, active = true, fullness = 100 } },
    equipment = {},
    hp_item = 0,
    mp_item = 0,
}
c.inventory.items = {
    { inventory_type = 5, slot = 1, item_id = 5000041 },
    { inventory_type = 2, slot = 3, item_id = 2000016, quantity = 10 },
    { inventory_type = 2, slot = 4, item_id = 2000018, quantity = 10 },
    { inventory_type = 1, slot = 1, item_id = 1812000, quantity = 1 },
}
c:start(true)
local wake = "agent-operation.request"
c:wait(function() return c:read(wake) == c.id .. "\n" end)
local h = c:session(c.id).return_value
assert(h.operation.kind == "pet_wear_set" and h.operation.manifest == "1812000:1;")
assert(h.resume.startup.resume_only and h.operation.pet_id == 5000041 and h.operation.instance == 4)
assert(h.resume.startup.missing == "1812001,1812002,1812003,1812004,1812005,1812006,1812007,1802053")
c:write(wake, "")
c.inventory.items[4] = nil
c.character.pet_care.equipment["23"] = 1812000
h.previous_session = c.id
h.result = {
    ok = true,
    status = "equipped",
    completed = 1,
    set_complete = false,
    character_id = c.character.id,
    map_id = c.world.map_id,
    scene_generation = c.world.scene_generation,
    pet_id = 5000041,
    instance = 4,
    manifest = "1812000:1;",
}
c:start({ agent_maintenance = true, agent_resume = h, handoff_from = c.id })
c:wait(function() return c:read(wake) == c.id .. "\n" end)
local fill = c:session(c.id).return_value
assert(fill.operation.kind == "pet_fill" and fill.operation.buy == 0)
assert(fill.operation.pet_id == 5000041 and fill.operation.instance == 4)
assert(fill.resume.startup.missing == h.resume.startup.missing)
c:write(wake, "")
fill.previous_session = c.id
c.character.pet_care.generation, c.world.scene_generation = 8, 3
fill.result = {
    ok = true,
    status = "partial",
    character_id = c.character.id,
    map_id = c.world.map_id,
    scene_generation = c.world.scene_generation,
    pet_id = 5000041,
    instance = 4,
    withdrawn = 0,
    purchased = 0,
    spent = 0,
}
c:start({ agent_maintenance = true, agent_resume = fill, handoff_from = c.id })
c:advance(11000)
assert(c:read("events.jsonl"):find("equipment_partial"))
assert(c:read(wake) == "")
local report = c:read("state.json")
assert(report:find('"pet_missing":"' .. h.resume.startup.missing .. '"'), report)
assert(report:find('"hp":"skipped"') and report:find('"mp":"skipped"'), report)

-- 新获得红药包，不依赖拣取袋。日常只穿红药包，再按真实穿戴栏核药，不能代绑蓝药。
c.inventory.items[4] = { inventory_type = 1, slot = 8, item_id = 1812002, quantity = 1 }
c:wait(function() return c:read(wake) == c.id .. "\n" end, 11000)
local later = c:session(c.id).return_value
assert(later.resume.upkeep and later.operation.manifest == "1812002:8;")
c:write(wake, "")
c.inventory.items[4] = nil
c.character.pet_care.equipment["24"] = 1812002
later.previous_session = c.id
later.result = h.result
later.result.scene_generation = c.world.scene_generation
later.result.manifest = later.operation.manifest
c:start({ agent_maintenance = true, agent_resume = later, handoff_from = c.id })
c:wait(function() return c:read(wake) == c.id .. "\n" end)
local potion = c:session(c.id).return_value.operation
assert(potion.kind == "pet_hp" and potion.slot == 3 and potion.item_id == 2000016)
