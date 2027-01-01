package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local early = require("lib.lpq.early")
local first, main, room, third = 922010100, 922010200, 922010201, 922010300

-- 真人队长不承担托管分片。无论有四、五、六人动手，六个责任带不交叠也不遗漏。
for _, map in ipairs({ first, main, third }) do
    for n = 4, 6 do
        local owners = {}
        for i = 1, n do
            local route = early.route(map, i, n)
            assert(#route >= 1)
            for j, band in ipairs(route) do
                assert(not owners[band])
                owners[band] = i
                if j > 1 then
                    local direction = map == third and band > 3 and 1 or -1
                    assert(band == route[j - 1] + direction)
                end
            end
        end
        for k = 1, 6 do
            assert(owners[k])
        end
    end
end

-- 全图传送不包括还在上一关的人。只卷入一人也要从下往上复核四层，有帮手时并行开上层箱。
assert(table.concat(early.route(room, 1, 1), ",") == "1,2,3,4")
for i = 2, 4 do
    assert(early.route(room, i, 6)[1] == 6 - i)
end
assert(#early.route(room, 5, 6) == 0)

-- 依据地图各箱实际高度核对终态计数；每次去掉一个末击，所在带都不能判清。
local function verify(map, template, heights)
    local boxes = {}
    for i, y in ipairs(heights) do
        boxes[i] = { object_id = i, template_id = template, y = y, state = 4 }
    end
    local _, _, missing = early.observe(map, {}, { reactors = boxes })
    for _, pending in ipairs(missing) do
        assert(not pending)
    end
    for i, box in ipairs(boxes) do
        local band = early.band(map, box.y)
        local seen = {}
        box.state = 3
        local _, live, pending = early.observe(map, seen, { reactors = boxes })
        assert(#live == 1 and live[1] == box and pending[band])
        local _, gone, unknown = early.observe(map, seen, { reactor_departures = { box } })
        assert(#gone == 0 and unknown[band])
        box.state = 4
        local _, _, done = early.observe(map, seen, { reactor_departures = { box } })
        assert(not done[band] and seen[i] == band)
    end
end
verify(main, 2202003, { 129, -178, -489, -738, -770, -889, -1108, -1133, -1661, -1860, -2355 })
verify(room, 2202003, { -804, -1460, -2209, -3113 })
verify(third, 2201001, { -160, -160, -640, -1247, -1879, -2428, -2157, -1135 })

local trap = { object_id = 40, template_id = 2200002, y = -2123, state = 3 }
local opened = {}
local current, boxes = early.observe(main, opened, { reactors = { trap } })
assert(current == trap and #boxes == 0)
assert(not early.observe(main, opened, { reactor_departures = { trap } }))
trap.state = 4
assert(early.observe(main, opened, { reactor_departures = { trap } }) == trap and not next(opened))
local _, _, unread = early.observe(room, {}, {})
assert(unread[1] and unread[2] and unread[3] and unread[4])

-- 就近补漏以高度为先，等距时按名册派一个人，跳过不在本图的角色。
local peers = { [6] = { x = 20, y = -713 }, [2] = { x = 0, y = -713 }, [5] = { x = 10, y = -751 } }
assert(early.helper({ 3, 6, 2, 5 }, peers, { x = 10, y = -713 }) == 6)
assert(early.helper({ 3, 6, 2, 5 }, peers, { x = 20, y = -751 }) == 5)
print("时空裂缝前三关：分层巡查、陷阱分队、终态缺读及就近补漏通过")
