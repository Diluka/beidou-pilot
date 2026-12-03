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
        local target = state.rope_approach_x or grab.destination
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

print("movement M3 rope tests passed")

-- 6) 轻功模型下斜跳抓绳的起跳偏移应随 speed/jump 变化；越过绳轴后不反向。
do
    local function approach_offset(motion)
        local c = {x = grab.destination, y = 120, on_ground = true, on_rope = false, hp = 100}
        local p = new_player()
        local s = edges.new(grab, graph, c, 0, {motion = motion})
        edges.step(s, 0, c, p, 0)
        return math.abs(grab.destination - s.rope_approach_x)
    end
    local base = assert(approach_offset(nil))
    local fast = assert(approach_offset({max_speed = 180, max_jump_height = 150}))
    assert(fast > base, "higher speed/jump must increase the lateral approach offset")

    local c = {x = grab.destination + 20, y = 120, on_ground = false, on_rope = false, hp = 100}
    local p = new_player()
    local s = edges.new(grab, graph, c, 0, {})
    s.phase, s.phase_at, s.airborne, s.jump_held, s.rope_jump_sign = "grab_flight", 0, true, false, 1
    local before = #p.moves
    edges.step(s, 0.1, c, p, 0)
    for index = before + 1, #p.moves do
        assert(p.moves[index] ~= "left", "rope flight must not steer back after passing the rope x")
    end
end

