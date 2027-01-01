package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local usage = require("lib.supply.usage")
local supplies = require("lib.supply.plan")
local temp = assert(io.popen("mktemp -d tmp/bot-test-build/hunt-usage.XXXXXX"))
local root = assert(temp:read("l"))
assert(temp:close())

local catalog = supplies.compile({items = {
    {item_id = 2000001, recovery = {hp = 500}, stack_max = 100},
    {item_id = 2000002, recovery = {hpR = 50}, stack_max = 100},
    {item_id = 2000003, recovery = {mpR = 50}, stack_max = 100},
    {item_id = 2000004, recovery = {hpR = 50, mp = 500}, stack_max = 100},
    {item_id = 2000005, recovery = {hp = 500}, mixed = true, stack_max = 100},
    {item_id = 2060000, stack_max = 1000}, {item_id = 2061000, stack_max = 1000},
    {item_id = 2070000, stack_max = 500}, {item_id = 2330000, stack_max = 500},
}})

local function fixture(id, weapon)
    local game = {
        world = {ready = true, map_id = 100, scene_generation = 1},
        character = {status = "ok", id = id, level = 40, hp = 1000, mp = 1000, max_hp = 1000, max_mp = 1000},
        inventory = {status = "ok", checksums_valid = true, capacities = {["2"] = 24},
            equipped = {{slot = -11, item_id = weapon}}, items = {}},
    }
    local items = game.inventory.items
    for slot, item in ipairs({2000001, 2000001, 2000002, 2000003, 2000004, 2000005,
        2060000, 2061000, 2070000, 2330000, 2070007}) do
        items[slot] = {inventory_type = 2, slot = slot, item_id = item, quantity = 50}
    end
    local function observe(state, now, hunt)
        local p = supplies.plan(game, catalog, false)
        usage.observe(state, game, p, catalog, now, hunt)
    end
    return game, items, observe
end

do
    local game, items, observe = fixture(1, 1472000)
    local state = usage.new(root)
    game.character.mp = 100
    observe(state, 0, "hunt")
    items[1].quantity, items[2].quantity = 20, 80 -- 同号挪格
    items[3].quantity, items[4].quantity = 48, 49
    items[5].quantity, items[6].quantity = 49, 1 -- 双恢复计蓝，混合药不计
    items[9].quantity, items[10].quantity, items[11].quantity = 46, 42, 40 -- 枪弹和高等级镖不计
    observe(state, 1, "hunt")
    items[3].quantity, items[9].quantity = 70, 90 -- 拾取不冲减历史消耗
    for i = 2, 59 do observe(state, i, "hunt") end
    assert(not usage.targets(state, 1))
    observe(state, 60, "hunt")
    local restored = usage.new(root)
    local t = usage.targets(restored, 1.0)
    assert(t.seconds == 60 and t.hp == 240 and t.mp == 240 and t.family == 207 and t.ammo == 480)
    t.hp = 0
    assert(usage.targets(restored, 1).hp == 240 and not usage.targets(restored, 2))
    observe(state, 61.5, "hunt")
    assert(usage.flush(state))
    assert(usage.targets(state, 1).seconds == 61.5)
    state = usage.new(root)
    t = usage.targets(state, 1)
    assert(t.seconds == 61.5 and t.hp == 235 and t.mp == 235 and t.ammo == 469)
    items[9].quantity = 1
    for i = 1, 601 do observe(state, i, "next") end
    t = usage.targets(state, 1)
    assert(t.seconds >= 540 and t.seconds <= 602 and t.hp == 0 and t.mp == 0 and t.ammo == 0)
    game.inventory.equipped[1].item_id, items[10].quantity = 1492000, 35
    for i = 602, 661 do observe(state, i, "next") end
    assert(not usage.targets(state, 1))
    observe(state, 662, "next")
    t = usage.targets(state, 1)
    assert(t.seconds == 60 and t.family == 233 and t.ammo == 0)
end

do
    local game, items, observe = fixture(2, 1302000)
    local state = usage.new(root)
    observe(state, 0, "a")
    game.character.hp, game.character.mp = 800, 650
    observe(state, 1, "a")
    items[5].quantity, game.character.mp = 49, 1000 -- 双恢复只计蓝，与前一拍的蓝耗不叠加
    observe(state, 2, "a")
    game.character.hp, game.character.max_hp = 400, 400 -- 上限变化不计扣血
    for i = 3, 30 do observe(state, i, "a") end
    assert(usage.flush(state))
    state = usage.new(root)
    for i = 1, 31 do observe(state, i, "b") end
    local t = usage.targets(state, 2)
    assert(t.seconds == 60 and t.hp == 60 and t.mp == 120 and not t.family and not t.ammo)
end

do
    local game, items, observe = fixture(3, 1302000)
    local state = usage.new(root)
    observe(state, 0, "a")
    observe(state, 1, nil)
    items[1].quantity = 45
    observe(state, 2, "a")
    game.shop = {open = true}
    observe(state, 3, "a")
    game.shop, items[1].quantity = nil, 40
    observe(state, 4, "a")
    game.world.ready = false
    observe(state, 5, "a")
    game.world.ready, items[1].quantity = true, 35
    observe(state, 6, "a")
    game.inventory.checksums_valid = false
    observe(state, 7, "a")
    game.inventory.checksums_valid, items[1].quantity = true, 30
    observe(state, 8, "a")
    items[1].quantity = nil
    observe(state, 9, "a")
    items[1].quantity = 25
    observe(state, 10, "a")
    game.world.map_id, items[1].quantity = 200, 20
    observe(state, 11, "a")
    game.world.scene_generation, items[1].quantity = 2, 15
    observe(state, 12, "a")
    game.character.id = 4
    observe(state, 13, "a")
    game.character.id, items[1].quantity = 3, 10
    observe(state, 14, "a")
    game.inventory.equipped[1].item_id, items[1].quantity = 1312000, 5
    observe(state, 15, "a")
    items[1].quantity = 4
    observe(state, 16, "b")
    items[1].quantity = 1
    for i = 100, 160 do observe(state, i, "b") end
    local t = usage.targets(state, 3)
    assert(t.seconds == 60 and t.hp == 0 and t.mp == 0 and not usage.targets(state, 4))
    local damaged = assert(io.open(root .. "/hunt-usage-3.dat", "r+b"))
    assert(damaged:seek("end", -5))
    assert(damaged:write("\1"))
    assert(damaged:close())
    assert(not usage.targets(usage.new(root), 3))
    local file = assert(io.open(root .. "/hunt-usage-3.dat", "wb"))
    assert(file:write("return error('not executable')"))
    assert(file:close())
    assert(not usage.targets(usage.new(root), 3))
end

do
    local game, _, observe = fixture(5, 1302000)
    local state = usage.new(root)
    for i = 0, 60 do
        game.character.hp = 1000 - math.min(i, 15) * 40
        observe(state, i, "hunt")
    end
    assert(usage.targets(state, 5).hp == 180) -- 600 点伤害折 1.5 瓶
end

for weapon, expected in pairs({[1452000] = {2060, 1}, [1462000] = {2061, 2}, [1472063] = {0, 3}, [1492000] = {233, 4}}) do
    local _, items, observe = fixture(weapon, weapon)
    local state = usage.new(root)
    observe(state, 0, "hunt")
    items[7].quantity, items[8].quantity, items[10].quantity = 49, 48, 46
    for i = 1, 60 do observe(state, i, "hunt") end
    local t = usage.targets(state, weapon)
    assert(t.family == expected[1] and t.ammo == 120 * expected[2])
end

print("hunt usage: ok")
