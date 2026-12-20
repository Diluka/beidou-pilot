package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local catalog = require("lib.agent.condition_catalog")
local path = os.tmpname()
local function read(text)
    local file = assert(io.open(path, "wb"))
    assert(file:write(text))
    assert(file:close())
    return catalog.read(path)
end

local row = "3001003\t1\tacc=12\tmpCon=0\tpdd=-5\n"
local data = assert(read("1\t3\n1\t1\tx=105\n" .. row .. "3001003\t2\ttime=90\tx=7\n"))
assert(data.skills[1][1].x == 105)
local levels = data.skills[3001003]
assert(levels[1].acc == 12 and levels[1].mpCon == 0 and levels[1].pdd == -5)
assert(levels[2].x == 7 and levels[2].time == 90 and not levels[2].mpCon and not levels[3])
assert(next(data.undead) == nil)
local v2 = "2\t1\t2\n" .. row
local mixed = assert(read(v2 .. "1\t1\n3001003\t0\n"))
assert(mixed.skills[3001003][1].mpCon == 0)
assert(mixed.undead[1] == true and mixed.undead[3001003] == false and mixed.undead[2] == nil)
for _, mobs in ipairs({
    "", "1\t0\n", "1\t0\n2\t1", "1\t0\n1\t1\n", "1\t1\n2\t2\n", "1\t0\n0\t1\n", "1\t0\n2\t1\n3\t1\n",
}) do
    local partial = assert(read(v2 .. mobs))
    assert(partial.skills[3001003][1].acc == 12 and next(partial.undead) == nil)
end
for _, text in ipairs({
    "", "1\t0\n", "2\t1\n" .. row, "1\t2\n" .. row, "1\t1\n" .. row .. row, "1\t2\n" .. row .. row,
    "1\t1\n1\t0\tx=1\n", "1\t1\n1\t1\tx=1\tx=2\n", "1\t1\n1\t1\tx=bad\n", "1\t1\n1\t1\tx=2",
}) do
    local result, reason = read(text)
    assert(not result and reason == "condition_catalog_invalid")
end
assert(os.remove(path))
assert(select(2, catalog.read(path)) == "condition_catalog_unavailable")
assert(select(2, catalog.read(nil)) == "condition_catalog_unavailable")
