-- 塔内没有同图捷径。fieldLimit 含 0x20000 的房间禁下穿，仍可沿绳下降。
local common = { dense = true, no_shortcuts = true }
local dark = { dense = true, no_shortcuts = true, no_downjump = true }
local side_rooms = {
    dense = true,
    no_shortcuts = true,
    walkoffs = {
        { min_x = 141, side = -1 },
        { max_x = -141, side = 1 },
        { target_y = -2014, via = { x = 0, y = -2490 }, side = 1 },
    },
}
local maps = {
    [922010100] = {
        dense = true,
        no_shortcuts = true,
        walkoffs = { { min_x = 1, min_y = -2288, max_y = -1991, side = 1 } },
    },
    [922010201] = { dense = true, no_shortcuts = true, walkoffs = { { max_x = -58, max_y = -3410, side = 1 } } },
    [922010501] = dark,
}
for map = 922010401, 922010405 do
    maps[map] = dark
end
for map = 922010502, 922010505 do
    maps[map] = side_rooms
end

return function(map) return maps[map] or common end
