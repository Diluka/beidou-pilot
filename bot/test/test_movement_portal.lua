package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local movement_graph = require("lib.movement.graph")
local terrain = require("lib.terrain")

local fixture = dofile("bot/test/fixtures/map_100000000.lua")
local portals = {
    {index = 26, name = "hp01", x = -377, y = 273, type = 10,
        target_map_id = 100000000, target_name = "hp01_1"},
    {index = 27, name = "hp01_1", x = 5801, y = 454, type = 10,
        target_map_id = 100000000, target_name = "hp01"},
}
local data = {navigation = fixture.navigation, portals = portals}
local graph = assert(movement_graph.build(data, fixture.map_id))
assert(#graph.shortcuts == 2, "both records describe same-map travel")

local function forced_portal()
    local blocked = {["27:29"] = true, ["29:28"] = true, ["28:26"] = true}
    local list, reason = terrain.plan(graph, 27, 26, {blocked = blocked})
    assert(list, "portal plan unavailable: " .. tostring(reason))
    return list[1]
end

local edge = forced_portal()
assert(edge.kind == "portal" and edge.from == 27 and edge.to == 26,
    "blocked ordinary route should force the portal edge")
assert(edge.map_id == 100000000 and edge.activation == "up")

-- 入口位置从图中解析；只检查该方向，不能从另一端推断可以反向通过。
local function source()
    local changed = assert(movement_graph.build(data, fixture.map_id))
    for _, candidate in ipairs(changed.shortcuts) do
        if candidate.name == "hp01" then return candidate end
    end
end
portals[1].x, portals[1].y = -376, 273
local moved = assert(source())
assert(moved.x == -376 and moved.from == 26)
portals[1].target_map_id = 100000001
assert(not source())
portals[1].target_map_id, portals[1].script = edge.map_id, "custom"
assert(not source())
portals[1].script, portals[1].y = nil, -10000
assert(not source())

print("movement M4 portal tests passed")
