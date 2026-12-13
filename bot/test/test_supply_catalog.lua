package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local loader = require("lib.agent.supply_catalog")
local plan = require("lib.supply.plan")

local text = "1\t2120000\t7\t1\n"
    .. "2000001\t100\t0\t150\t0\t0\t0\n"
    .. "2000002\t150\t10\t0\t0\t50\t25\n"
    .. "2030000\t100\t0\t0\t0\t0\t0\n"
    .. "2060000\t2000\t0\t0\t0\t0\t0\n"
    .. "2070000\t500\t10\t0\t0\t0\t0\t1\n"
    .. "2120000\t200\t0\t0\t0\t0\t0\n"
    .. "2330000\t800\t10\t0\t0\t0\t0\t0\n"
    .. "1\t10\t20\t3\t2000001\t2030000\t2120000\n"

local path = os.tmpname()
local function read(contents)
    local file = assert(io.open(path, "wb"))
    assert(file:write(contents))
    assert(file:close())
    return loader.read(path)
end

local data = assert(read(text))
local mixed = assert(read((text:gsub("150\t0\t0\t0\n", "150\t0\t0\t0\t1\n"))))
assert(mixed.items[1].mixed and not mixed.items[2].mixed)
assert(data.food_id == 2120000 and not data.by_id and #data.items == 7 and #data.shops == 1)
local catalog = plan.compile(data)
local items = catalog.by_id
assert(#catalog.medicines == 2 and items[2000001].recovery.hp == 150 and items[2000001].stack_max == 100)
assert(items[2000002].req_level == 10 and items[2000002].recovery.hpR == 50 and items[2000002].recovery.mpR == 25)
assert(items[2030000].stack_max == 100 and items[2060000].stack_max == 2000 and items[2120000].stack_max == 200)
assert(items[2070000].base_stack_max == 500 and not items[2070000].stack_max and items[2070000].basic)
assert(items[2330000].base_stack_max == 800 and not items[2330000].stack_max and items[2330000].basic)
assert(items[2070000].recharge_priced and items[2330000].recharge_priced == false)
assert(read((text:gsub("2120000\n$", "2330000\n"))).shops[1].recharge)
local shop = catalog.shops[1]
assert(shop.map_id == 1 and shop.npc_id == 10 and shop.shop_id == 20 and shop.recharge == false)
assert(catalog.sold[2000001] and not catalog.sold[2000002] and catalog.sold[2120000])
local items_only = "2\t2120000\t7\t0\n" .. text:match("^[^\n]+\n(.*)1\t10\t20\t3\t")
local care = plan.compile(assert(read(items_only)))
assert(#care.shops == 0 and #care.medicines == 2 and care.by_id[2120000].stack_max == 200)

for _, invalid in ipairs({
    text:gsub("0\t1\n2120000", "0\t2\n2120000"), text:gsub("0\t1\n2120000", "0\n2120000"),
    "2\t2120000\t0\t0\n", items_only:gsub("^2", "1"),
    "", "return {}\n", text:sub(1, -2), text .. "1\n", text:gsub("^1", "2"), text:gsub("100", "0", 1),
    text:gsub("2000002", "2000001"), text:gsub("150", "1e3"), text:gsub("150", "\t150"),
    text:gsub("150", "2147483648"), text:gsub("2120000\n$", "2120001\n"), (text:gsub("\t3\t", "\t2\t")),
}) do
    local result, reason = read(invalid)
    assert(result == nil and reason == "supply_catalog_invalid")
end
assert(os.remove(path))
local missing, reason = loader.read(path)
assert(missing == nil and reason == "supply_catalog_unavailable")
