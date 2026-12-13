package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- movement M3 绳边离线用例：用 synthetic 夹具的 rope_grab / rope_climb / rope_leave
-- 边，脚本化角色状态验证抓绳、攀爬、离开与落点判定。
local edges = require("lib.movement.edges")
local terrain = require("lib.terrain")

local fixture = dofile("bot/test/fixtures/synthetic.lua")
local graph = assert(terrain.build(fixture.navigation))

local function plan_edges(from, to)
    local list, reason = terrain.plan(graph, from, to)
    assert(list and #list > 0, "plan " .. from .. "->" .. to .. " unavailable: " .. tostring(reason))
    return list
end

local function new_player()
    local player = {moves = {}, jumps = 0, jump_held = false}
    function player.move(direction, _axis)
        player.moves[#player.moves + 1] = direction
        player.last_direction = direction
        return true
    end
    function player.jump(value)
        if value == false then
            player.jump_held = false
        else
            player.jumps = player.jumps + 1
            player.jump_held = true
        end
        return true
    end
    return player
end

local function run(edge_state, character, player, behavior, velocity)
    local now = 0
    for _ = 1, 500 do
        local status, reason = edges.step(edge_state, now, character, player,
            type(velocity) == "function" and velocity() or velocity)
        if status ~= "running" then return status, reason end
        now = now + 0.03
        if behavior then behavior(now) end
    end
    return "timeout"
end

local list = plan_edges(3, 4)
assert(#list == 3, "synthetic rope plan should have three edges")
local grab, climb, leave = list[1], list[2], list[3]
assert(grab.kind == "rope_grab" and climb.kind == "rope_climb" and leave.kind == "rope_leave",
    "unexpected synthetic rope plan")

-- 1) rope_grab：从侧面带惯性起跳抓绳，挂上 rope 后即完成并记录绳状态。
local character = {x = 250, y = 120, on_ground = true, on_rope = false, hp = 100}
local player = new_player()
local state = edges.new(grab, graph, character, 0, {})
local status, reason = run(state, character, player, function()
    if state.phase == "align" then
        local target = grab.destination
        if character.x < target then character.x = math.min(character.x + 2, target)
        elseif character.x > target then character.x = math.max(character.x - 2, target) end
    elseif state.phase == "grab_flight" and player.jumps > 0 then
        character.on_ground = false
        character.on_rope = true
        character.x = grab.destination
        character.y = grab.grab_y
    end
end, 0)
assert(status == "done", "rope_grab should attach: " .. tostring(reason))
assert(state.rope.active == true and state.rope.index == 1, "grab should record rope state")

-- 2) rope_climb：在绳上按目标 y 方向移动，到达目标高度后完成。
character = {x = 260, y = 120, on_ground = false, on_rope = true, hp = 100}
player = new_player()
state = edges.new(climb, graph, character, 0, {
    rope_active = true,
    rope_index = 1,
    rope_node = 5,
})
status, reason = run(state, character, player, function()
    if player.last_direction == "down" and character.on_ground == false then
        character.y = math.min(character.y + 3, 160)
    end
end, 0)
assert(status == "done", "rope_climb should reach target y: " .. tostring(reason))
assert(state.rope.active == true, "climb should keep rope state")

-- 3) rope_leave：从绳上向右跳离，落到目标平台后完成并清除绳状态。
character = {x = 260, y = 160, on_ground = false, on_rope = true, hp = 100}
player = new_player()
state = edges.new(leave, graph, character, 0, {
    rope_active = true,
    rope_index = 1,
    rope_node = 6,
})
local airborne = false
status, reason = run(state, character, player, function()
    if state.phase == "launch" or state.phase == "prehold" or state.phase == "flight" then
        if player.last_direction == "right" then character.x = math.min(character.x + 3, 268) end
    end
    if state.phase == "flight" and not airborne and player.jumps > 0 then
        airborne = true
        character.on_ground = false
        character.on_rope = false
    elseif state.phase == "flight" and airborne then
        character.x = 268
        character.y = 160
        character.on_ground = true
    end
end, 0)
assert(status == "done", "rope_leave should land on target platform: " .. tostring(reason))
assert(state.rope.active == false, "leave should clear rope state")

-- 4) 没有绳状态却执行 rope_climb：必须明确失败，不猜。
character = {x = 260, y = 120, on_ground = false, on_rope = false, hp = 100}
player = new_player()
state = edges.new(climb, graph, character, 0, {rope_active = false})
status, reason = edges.step(state, 0, character, player, 0)
assert(status == "failed" and reason == "rope_mismatch",
    "climb without rope should fail: " .. tostring(status) .. "/" .. tostring(reason))

-- 训练场中绳：正常速度与轻功都能顺着来路跳抓，落空后回到绳下再试。
local training = assert(require("lib.movement.graph").build({navigation = dofile("bot/test/fixtures/map_104040000.lua")}, 104040000))
local high = assert(terrain.plan(training, 1, 6, {start_x = 630, goal_x = 630}))[1]
assert(high.kind == "rope_grab" and high.destination == 675)
for _, sample in ipairs({{640, 125, 77, "right"}, {733, -175, 111, "left"}}) do
    local x, vx, height, direction = table.unpack(sample)
    local c = {x = x, y = 215, on_ground = true, on_rope = false, hp = 100}
    local p = new_player()
    local s = edges.new(high, training, c, 0, {motion = {speed = math.abs(vx), jump = height}})
    edges.step(s, 0, c, p, vx)
    assert(p.moves[1] == direction and p.moves[2] == "up" and p.jump_held)
    c.on_ground, c.y = false, 150
    edges.step(s, 0.3, c, p, vx)
    c.x, c.y, c.on_ground = 710, 215, true
    edges.step(s, 0.6, c, p, 0)
    assert(not p.jump_held and not p.last_direction)
    edges.step(s, 0.7, c, p, -125)
    assert(p.last_direction == "left" and p.jumps == 1)
    c.x = 675
    edges.step(s, 1, c, p, 0)
    assert(p.last_direction == "up" and p.jumps == 2)
    c.on_ground, c.on_rope, c.y = false, true, high.grab_y
    assert(edges.step(s, 1.3, c, p, 0) == "done" and not p.jump_held)
end

print("movement M3 rope tests passed")
