package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local movement_graph = require("lib.movement.graph")
local estimate = require("lib.movement.round_trip").estimate

local function floors(height, rope, portals)
    local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
    nav.platforms, nav.walls, nav.ropes = {}, {}, {}
    for i, y in ipairs({0, height}) do
        nav.platforms[i] = {index = i, left = 0, right = 300, open_left = false, open_right = false,
            segments = {0, 300, y, y}}
    end
    for kind in pairs(nav.candidates) do nav.candidates[kind] = {} end
    if height <= nav.model.jump_rise then nav.candidates.jumpup = {2.0, 1.0, 125, 125, height} end
    if rope then nav.ropes = {{index = 1, x = 100, y1 = 0, y2 = height - 25, platforms = {1, 0}}} end
    return assert(movement_graph.build({navigation = nav, portals = portals}, 730))
end

local graph = floors(60)
local c = {x = 25, y = 60, on_ground = true, on_rope = false, buffs_status = "ok", buffs = {},
    movement = {max_speed = 125, max_jump_height = 77}}
local flat = assert(estimate(graph, c, 2, 200))
assert(flat.from_platform == 2 and flat.out_ms == 1400 and flat.back_ms == 1400 and flat.total_ms == 2800)
assert(estimate(graph, c, 2, 25).total_ms == 0)
assert(not estimate(graph, c, 2, 301))
assert(not estimate(graph, c, 3, 200))
c.on_ground = false
assert(not estimate(graph, c, 2, 200))
c.on_ground, c.on_rope = true, true
assert(not estimate(graph, c, 2, 200))
c.on_rope, c.movement.max_speed = false, nil
assert(not estimate(graph, c, 2, 200))
c.movement.max_speed = 125

-- 去程竖跳在 x=125，返程下跳在 x=150；两端步行距离分别合计 150 和 200。
local up = assert(estimate(graph, c, 1, 75))
assert(up.out_ms == 1800 and up.back_ms == 2200 and up.total_ms == 4000)
local blocked = {["1.0:2.0"] = true}
local partial, why = estimate(graph, c, 1, 75, blocked)
assert(why == "no_return_path" and partial.reason == why and partial.out_ms == up.out_ms)
assert(not partial.back_ms and not partial.total_ms and blocked["1.0:2.0"])
assert(not estimate(graph, c, 1, 75, {["2:1:jumpup"] = true}))
assert(estimate(graph, c, 1, 75).total_ms == up.total_ms)

-- 同一张图、同一个角色对象；有效值已由客户端合成，不能再加一次 SPEED/JUMP。
c.movement.max_speed = 175
c.buffs = {{stat = "SPEED", value = 40, remaining_ms = 2100}, {stat = "JUMP", value = 20, remaining_ms = 2001}}
assert(estimate(graph, c, 2, 200).total_ms == 2000)
c.buffs[2].remaining_ms = 2000
partial, why = estimate(graph, c, 2, 200)
assert(why == "buff_expiring" and not partial.total_ms and not partial.back_ms)
c.buffs[2].remaining_ms = nil
assert(estimate(graph, c, 2, 200).reason == "buff_duration_unknown")
c.buffs, c.buffs_status = {}, "unavailable"
assert(not estimate(graph, c, 2, 200).total_ms)
c.buffs_status, c.movement.max_speed = "ok", 125
assert(estimate(graph, c, 2, 200).total_ms == flat.total_ms)
c.movement.max_jump_height = 55
assert(not estimate(graph, c, 1, 75))
c.y = 0
assert(estimate(graph, c, 2, 75).reason == "no_return_path")
c.movement.max_jump_height = 77
assert(estimate(graph, c, 2, 75).back_ms == up.out_ms)

local down = assert(estimate(floors(260), c, 2, 75))
assert(down.out_ms and not down.total_ms and down.reason == "no_return_path")
local climb = assert(estimate(floors(260, true), c, 2, 75))
assert(climb.back_ms > climb.out_ms and climb.total_ms == climb.out_ms + climb.back_ms)
c.movement.max_jump_height = 20
assert(estimate(floors(260, true), c, 2, 75).reason == "no_return_path", "cannot jump to the rope 25px above")
c.movement.max_jump_height = 77

-- 门间距离为零也必须等上次触发后的重用间隔；折返点前后的步行可抵扣等待。
local portals = floors(700, false, {
    {index = 1, name = "a", target_name = "b", type = 1, target_map_id = 730, x = 25, y = 0},
    {index = 2, name = "b", target_name = "a", type = 1, target_map_id = 730, x = 25, y = 700},
})
local via = assert(estimate(portals, c, 2, 50))
assert(via.out_ms == 400 and via.back_ms == 1000 and via.total_ms == 1400)
assert(estimate(portals, c, 2, 50, {["portal:2:1"] = true}).reason == "no_return_path")

-- 此缺口仅在运动参考覆盖时才有上行边，不能把执行器愿意尝试的末选跳跃当作返程。
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.walls, nav.ropes = {}, {}
for kind in pairs(nav.candidates) do nav.candidates[kind] = {} end
nav.platforms = {
    {index = 1, left = 0, right = 100, open_left = true, open_right = true, segments = {0, 100, 0, 0}},
    {index = 2, left = 164, right = 300, open_left = true, open_right = true, segments = {164, 300, 33, 33}},
}
local gap = assert(movement_graph.build({navigation = nav}))
assert(estimate(gap, c, 2, 200).reason == "no_return_path")
c.movement.max_speed, c.movement.max_jump_height = 175, 110.889
assert(estimate(gap, c, 2, 200).total_ms)
gap.walls = {128, -120, 120}
assert(not estimate(gap, c, 2, 200))
nav.platforms[2].left, nav.platforms[2].segments = 200, {200,300,0,0}
local wide = assert(movement_graph.build({navigation=nav}))
c.movement.max_speed, c.movement.max_jump_height = 125, 77
assert(not estimate(wide,c,2,250), "100px gap is outside the level flight envelope")
print("ordinary movement round trip ok")
