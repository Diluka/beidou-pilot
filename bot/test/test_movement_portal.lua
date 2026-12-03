package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- movement M4 门户边离线用例：验证 shortcut 目录精确匹配、强制门户路线与 portal 边执行。
local edges = require("lib.movement.edges")
local shortcut = require("lib.shortcut")
local terrain = require("lib.terrain")

local fixture = dofile("bot/test/fixtures/map_100000000.lua")
local graph = assert(terrain.build(fixture.navigation))
local portals = {
    {index = 26, name = "hp01", x = -377, y = 273, type = 10,
        target_map_id = 100000000, target_name = "hp01_1"},
    {index = 27, name = "hp01_1", x = 5801, y = 454, type = 10,
        target_map_id = 100000000, target_name = "hp01"},
}
local shortcuts = assert(shortcut.attach(graph, 100000000, portals))
assert(#shortcuts == 2, "verified shortcut catalog should attach both directions")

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

local player = {moves = {}, jumps = 0}
function player.move(direction, axis)
    player.moves[#player.moves + 1] = {direction = direction, axis = axis}
    player.last_direction = direction
    return true
end
function player.jump()
    player.jumps = player.jumps + 1
    return true
end

local character = {x = 5801, y = 454, on_ground = true, hp = 100}
local state = edges.new(edge, graph, character, 0, {})
local world = {ready = true, map_id = 100000000, scene_generation = 7}
local now = 0
local status
for _ = 1, 200 do
    status = edges.step(state, now, character, player, 0, function() return true end, world)
    if status ~= "running" then break end
    now = now + 0.03
    if now > 1 and character.on_ground == true then
        -- 模拟原版 Up 已触发传送：同一张图、场景代次不变，角色出现在目标坐标。
        character.x = edge.destination
        character.y = edge.target_y
        character.on_ground = true
    end
end
assert(status == "done", "portal edge should complete: " .. tostring(status))
local pressed
for _, call in ipairs(player.moves) do
    if call.direction == "up" and call.axis == "protected" then pressed = true end
end
assert(pressed, "portal edge should press Up with protection exactly once")

-- 精确目录不匹配时不应产生 shortcut（不能由相近名称推导）。
local mutated = {{index = 26, name = "hp01", x = -376, y = 273, type = 10,
    target_map_id = 100000000, target_name = "hp01_1"},
    {index = 27, name = "hp01_1", x = 5801, y = 454, type = 10,
        target_map_id = 100000000, target_name = "hp01"}}
local other = assert(terrain.build(fixture.navigation))
assert(#shortcut.attach(other, 100000000, mutated) == 0, "mutated portal must not attach")

print("movement M4 portal tests passed")
