package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- movement M2 边执行离线用例：用 map_100000000 夹具里的真实 plan 边/执行区间，
-- 驱动 jumpup / horizontal_jump / drop / downjump 的相位与落点判定。
local edges = require("lib.movement.edges")
local terrain = require("lib.terrain")

local fixture = dofile("bot/test/fixtures/map_100000000.lua")
local graph = assert(terrain.build(fixture.navigation))

local function plan_edge(from, to)
    local list, reason = terrain.plan(graph, from, to)
    assert(list and #list > 0, "plan " .. from .. "->" .. to .. " unavailable: " .. tostring(reason))
    return list[1]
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

local function run(edge_state, character, player, behavior, options)
    options = options or {}
    local now = 0
    local steps = 0
    while steps < 500 do
        steps = steps + 1
        local velocity = type(options.velocity) == "function" and options.velocity() or options.velocity
        local status, reason = edges.step(edge_state, now, character, player, velocity)
        if status ~= "running" then return status, reason, steps end
        now = now + 0.03
        if behavior then behavior(now, steps) end
        if options.velocity ~= nil and type(options.velocity) == "function" then
            -- 允许按真实 physics 读取；这里不额外处理。
        end
    end
    return "timeout"
end

-- 1) horizontal_jump：对齐/助跑/起跳/落地；执行区间来自 plan 的 directional_launch。
local edge = plan_edge(15, 20)
assert(edge.kind == "horizontal_jump" and type(edge.directional_launch) == "table")
local character = {x = 4150, y = 124, on_ground = true, hp = 100}
local player = new_player()
local state = edges.new(edge, graph, character, 0, {})
local jumped = false
local flight_ticks = 0
local status, reason = run(state, character, player, function(now, _)
    if state.phase == "align" then
        assert(state.walk_to == state.runup_start, "only the approach to the runup is a walk")
    else
        assert(not state.walk_to, "settling, runup and jumping must not authorize a travel attack")
    end
    if state.phase == "align" or state.phase == "settle" or state.phase == "runup" then
        local direction = player.last_direction
        if direction == "right" then character.x = character.x + 4 end
    elseif state.phase == "flight" and not jumped then
        jumped = true
        character.on_ground = false
        character.y = 124
    elseif state.phase == "flight" and jumped then
        flight_ticks = flight_ticks + 1
        if flight_ticks >= 3 then
            character.x = 4335
            character.y = 64
            character.on_ground = true
        end
    end
end, {velocity = function() return 0 end})
assert(status == "done", "horizontal_jump should land on target: " .. tostring(reason))
assert(player.jumps == 1, "horizontal_jump should jump exactly once")
assert(state.phase == "done")

-- #986: integrate ordinary V17 air steps from the captured launch. Do not snap
-- to the native steering point or declare a landing without observing contact.
do
    local fixture = dofile("bot/test/fixtures/map_103020000.lua")
    local forest = assert(require("lib.movement.graph").build(fixture, fixture.map_id))
    local function approach(speed)
        local path = assert(terrain.plan(forest, 6, 1, {speed=speed, max_jump_height=77.00625,
            current_attributes=true, allow_overhead_drop=true, allow_walkoff_drop=true}))
        local bridge = path[1]
        assert(bridge.kind == "horizontal_jump" and bridge.to == 1)
        local c = {x=bridge.directional_launch.start_x, y=335, on_ground=true}
        local p = new_player()
        local s = edges.new(bridge, forest, c, 0)
        assert(edges.step(s, 0, c, p, 0) == "running")
        assert(edges.step(s, 0.15, c, p, 0) == "running")
        assert(edges.step(s, 0.18, c, p, 0) == "running" and p.last_direction == "left")
        c.x = 3577
        return s, c, p
    end
    for _, speed in ipairs({125, 175}) do
        local s, c, p = approach(speed)
        assert(edges.step(s, 1, c, p, -speed) == "running" and p.jumps == 1)
        c.on_ground, c.y = false, c.y - 1
        local vy = -555
        for step = 1, 40 do
            assert(p.last_direction == "left")
            local next_vy = math.min(vy + 60, 670)
            c.y, c.x = c.y + (vy + next_vy) * 0.015, c.x - speed * 0.03
            vy = next_vy
            if c.y >= 575 then
                assert(c.x < s.edge.destination and terrain.platform_at(forest, c.x, 575, 0) == 1)
                c.y, c.on_ground = 575, true
            end
            local result = edges.step(s, 1 + step * 0.03, c, p, -speed)
            if c.on_ground then assert(result == "done"); break end
            assert(result == "running")
        end
        assert(s.phase == "done" and p.jumps == 1 and not p.jump_held and not p.last_direction)
    end
    local s, c, p = approach(125)
    local result, failure = edges.step(s, 1, c, p, -50)
    assert(result == "failed" and failure == "runup_unavailable" and p.jumps == 0 and not p.last_direction)
    s, c, p = approach(125)
    assert(edges.step(s, 1, c, p, -125) == "running" and p.jumps == 1)
    c.on_ground = false
    assert(edges.step(s, 1.1, c, p, -125) == "running")
    c.on_ground = true
    result, failure = edges.step(s, 1.2, c, p, 0)
    assert(result == "failed" and failure == "landing_mismatch" and not p.jump_held and not p.last_direction)
end

-- 1b) 空中越过落点后只松手，不反向拉回，避免轻功速度下左右摇摆。
do
    local over_character = {x = edge.destination + 20, y = 64, on_ground = false, on_rope = false, hp = 100}
    local over_player = new_player()
    local over_state = edges.new(edge, graph, over_character, 0, {})
    over_state.phase, over_state.phase_at, over_state.airborne, over_state.jump_held = "flight", 0, true, false
    local before = #over_player.moves
    edges.step(over_state, 0.1, over_character, over_player, 0)
    for index = before + 1, #over_player.moves do
        assert(over_player.moves[index] ~= "left", "must not steer backward after passing the landing x")
    end
end

-- 1c) 对齐时越过目标后停止，不反向，避免在平台上左右来回走。
do
    local align_character = {x = 4150, y = 124, on_ground = true, on_rope = false, hp = 100}
    local align_player = new_player()
    local align_state = edges.new(edge, graph, align_character, 0, {})
    align_state.phase = "align"
    align_state.align_direction = "right"
    align_character.x = (align_state.runup_start or align_character.x) + 20
    local before = #align_player.moves
    edges.step(align_state, 0.1, align_character, align_player, 0)
    for index = before + 1, #align_player.moves do
        assert(align_player.moves[index] ~= "left", "alignment must stop after crossing the target x")
    end
    assert(align_state.phase == "settle", "crossed alignment enters settle instead of reversing")
end

-- 2) jumpup（垂直）：站在源平台对齐后原地起跳，落到目标平台。
edge = plan_edge(20, 24)
assert(edge.kind == "jumpup")
character = {x = 4455, y = 64, on_ground = true, hp = 100}
player = new_player()
state = edges.new(edge, graph, character, 0, {})
jumped = false
status, reason = run(state, character, player, function()
    if state.phase == "flight" and not jumped then
        jumped = true
        character.on_ground = false
    elseif state.phase == "flight" and jumped then
        character.x = 4455
        character.y = 4
        character.on_ground = true
    end
end, {velocity = function() return 0 end})
assert(status == "done", "vertical jumpup should land on target: " .. tostring(reason))

-- 3) drop：走到落点后走下平台，落到目标平台。
edge = plan_edge(15, 17)
assert(edge.kind == "drop")
character = {x = 4305, y = 124, on_ground = true, hp = 100}
player = new_player()
state = edges.new(edge, graph, character, 0, {})
local airborne, landed = false, false
status, reason = run(state, character, player, function()
    if (state.phase == "align" or state.phase == "launch") and player.last_direction == "right" then
        character.x = character.x + 4
    end
    if character.x >= 4313 and character.on_ground == true then
        character.on_ground = false
        airborne = true
    end
    if state.phase == "wait" and airborne and not landed then
        landed = true
        character.x = 4347
        character.y = 184
        character.on_ground = true
    end
end, {velocity = function() return 0 end})
assert(status == "done", "drop should land on target: " .. tostring(reason))

-- 4) downjump：原地起跳后落到目标平台。
edge = plan_edge(15, 29)
assert(edge.kind == "downjump")
local target_y = graph.platforms[edge.to].segments[3]
character = {x = edge.x, y = 124, on_ground = true, hp = 100}
player = new_player()
state = edges.new(edge, graph, character, 0, {})
local down_airborne = false
status, reason = run(state, character, player, function()
    if state.phase == "flight" and not down_airborne then
        down_airborne = true
        character.on_ground = false
    elseif state.phase == "flight" and down_airborne then
        character.x = edge.x
        character.y = target_y
        character.on_ground = true
    end
end, {velocity = function() return 0 end})
assert(status == "done", "downjump should land on target: " .. tostring(reason))

-- 4b) 下跳位置是目标平台的区间，不是 edge.x 单点；当前 x 已覆盖落点时不横走。
do
    local target_platform = graph.platforms[edge.to]
    local candidate
    for _, dx in ipairs({5, -5, 10, -10, 20, -20}) do
        local x = edge.x + dx
        if x >= target_platform.left + 1 and x <= target_platform.right - 1
            and terrain.platform_at(graph, x, 124, 20) == edge.from then
            candidate = x
            break
        end
    end
    assert(candidate ~= nil, "need an in-interval downjump position")
    local interval_character = {x = candidate, y = 124, on_ground = true, hp = 100}
    local interval_player = new_player()
    local interval_state = edges.new(edge, graph, interval_character, 0, {})
    edges.step(interval_state, 0, interval_character, interval_player, 0)
    for _, move in ipairs(interval_player.moves) do
        assert(move ~= "left" and move ~= "right", "downjump must not align horizontally inside its landing interval")
    end
    assert(interval_state.phase == "prehold", "downjump enters prehold immediately when the landing interval covers x")
end

-- 5) 落错平台：horizontal_jump 落到源平台应明确失败，而不是报到达。
edge = plan_edge(15, 20)
character = {x = 4205, y = 124, on_ground = true, hp = 100}
player = new_player()
state = edges.new(edge, graph, character, 0, {})
jumped = false
status, reason = run(state, character, player, function()
    if state.phase == "runup" and player.last_direction == "right" then
        character.x = character.x + 4
    end
    if state.phase == "flight" and not jumped then
        jumped = true
        character.on_ground = false
    elseif state.phase == "flight" and jumped then
        character.x = 4205
        character.y = 124
        character.on_ground = true
    end
end, {velocity = function() return 0 end})
assert(status == "failed" and reason == "landing_mismatch",
    "wrong landing platform should fail: " .. tostring(status) .. "/" .. tostring(reason))

-- 6) 执行区间偏移：offset 改变助跑起点，但仍限制在 corridor 内。
edge = plan_edge(15, 20)
state = edges.new(edge, graph, {x = 4205, y = 124, on_ground = true}, 0, {offset = 12})
local contract = edge.directional_launch
assert(state.runup_start == contract.start_x + 12, "offset should move the runup start")
state = edges.new(edge, graph, {x = 4205, y = 124, on_ground = true}, 0, {offset = 1000})
assert(state.runup_start <= contract.corridor_right - 8, "offset must stay inside the corridor")

print("movement M2 edge tests passed")
