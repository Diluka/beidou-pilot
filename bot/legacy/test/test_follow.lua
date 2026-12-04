package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local io_module = require("lib.io")
local saved_event = io_module.event
local events = {}
io_module.event = function(_, kind, data)
    events[#events + 1] = {kind = kind, data = data}
    return true
end

local follow = require("legacy.lib.follow")
local function context(players)
    return {
        tick = {time = 0},
        state = {bot = {config = {}}},
        game = {
            scene = {players = players},
            player = setmetatable({}, {__index = function() error("follow must not access player") end}),
        },
    }
end

local function world(distance, owner_id, owner_name, platform)
    if platform == nil then platform = 1 elseif platform == false then platform = nil end
    return {
        character = {x = 100, y = 200, platform = 1},
        owner = {
            present = true,
            character_id = owner_id,
            name = owner_name,
            x = 100 + distance,
            y = 300,
            platform = platform,
        },
    }
end

local function assert_wait(action, reason)
    assert(action.kind == "wait" and action.reason == reason,
        ("expected wait/%s, got %s/%s"):format(reason, tostring(action.kind), tostring(action.reason)))
end

local ctx = context({{character_id = 12, name = "Owner", x = 221, y = 300}})
local action = follow.update(ctx, world(121, 12, "Owner"))
assert(action.kind == "move" and action.x == 221 and action.y == 300 and action.stop_distance == 40,
    "an owner more than 80 pixels away must produce a move action")

ctx = context({
    {character_id = 13, name = "Owner", x = 999, y = 500},
    {character_id = 12, name = "Renamed", x = 221, y = 300},
})
action = follow.update(ctx, world(121, 12, "Owner"))
assert(action.kind == "move" and action.x == 221,
    "when both IDs are available, matching must use the character ID rather than the name")

ctx = context({{name = "Owner", x = 221, y = 300}})
action = follow.update(ctx, world(121, 12, "Owner"))
assert(action.kind == "move" and action.x == 221,
    "when either ID is unavailable, matching must fall back to the exact name")

ctx = context({{character_id = 12, name = "Owner", x = 139, y = 200}})
action = follow.update(ctx, world(39, 12, "Owner"))
assert_wait(action, "close_enough")

ctx.game.scene.players[1].x = 140
action = follow.update(ctx, world(40, 12, "Owner"))
assert_wait(action, "deadband")
ctx.game.scene.players[1].x = 180
action = follow.update(ctx, world(80, 12, "Owner"))
assert_wait(action, "deadband")
ctx.game.scene.players[1].x = 220
ctx.game.scene.players[1].y = 300
action = follow.update(ctx, world(120, 12, "Owner"))
assert(action.kind == "move" and action.x == 220 and action.y == 300 and action.stop_distance == 40,
    "the locked 40/80 boundaries and 120-pixel move case must be preserved")

ctx = context({{character_id = 13, name = "Owner", x = 500, y = 300}})
action = follow.update(ctx, world(200, 12, "Owner"))
assert_wait(action, "owner_absent")

action = follow.update(context({}), {
    character = {x = 0, y = 0},
    owner = {present = false, character_id = 12, name = "Owner"},
})
assert_wait(action, "owner_absent")

action = follow.update(context({{character_id = 12, name = "Owner", x = 100, y = 200}}),
    world(121, 12, "Owner", false))
assert_wait(action, "owner_platform_unknown")

-- Owner airborne: do not replan toward an intermediate jump position.
local air_ctx = context({{character_id = 12, name = "Owner", x = 221, y = 250,
    velocity = {x = 0, y = -120}}})
action = follow.update(air_ctx, world(121, 12, "Owner"))
assert_wait(action, "owner_airborne")

-- An absent owner is recorded after the initial 30-second interval, then throttled.
local absent_context = context({})
local absent_world = {character = {x = 0, y = 0}, owner = {present = false, character_id = 12, name = "Owner"}}
for now = 0, 31 do
    absent_context.tick.time = now
    action = follow.update(absent_context, absent_world)
    assert_wait(action, "owner_absent")
end
assert(#events == 1 and events[1].kind == "owner_absent" and events[1].data.reason == "owner_absent",
    "one event must be logged during the first 31 seconds of continuous absence")
absent_context.tick.time = 59
follow.update(absent_context, absent_world)
assert(#events == 1, "owner absence events must be throttled to 30 seconds")
absent_context.tick.time = 60
follow.update(absent_context, absent_world)
assert(#events == 2, "a continuing absence must be logged again after another 30 seconds")

absent_context.game.scene.players = {{character_id = 12, name = "Owner", x = 221, y = 100}}
absent_context.tick.time = 61
action = follow.update(absent_context, world(121, 12, "Owner"))
assert(action.kind == "move" and absent_context.state.follow_owner_absent_since == nil
    and absent_context.state.follow_owner_absent_event_at == nil,
    "finding the owner must clear the absence event throttle")
absent_context.game.scene.players = {}
absent_context.tick.time = 62
follow.update(absent_context, absent_world)
absent_context.tick.time = 91
follow.update(absent_context, absent_world)
assert(#events == 2, "a new absence episode must start its own 30-second interval")
absent_context.tick.time = 92
follow.update(absent_context, absent_world)
assert(#events == 3, "a new absence episode must eventually emit its event")

-- Captured Henesys step ownership must use the matched owner's real position,
-- not a stale owner platform, and must choose the adjacent edge in either direction.
local terrain = require("lib.terrain")
local step_graph=assert(terrain.build(dofile("bot/test/fixtures/map_100000000.lua").navigation))
local function step_follow(character,matched,reported_platform)
    local step_ctx=context({matched})
    step_ctx.state.graph=step_graph
    return follow.update(step_ctx,{character=character,owner={present=true,character_id=matched.character_id,
        name=matched.name,x=matched.x,y=matched.y,platform=reported_platform}})
end
local left_action=step_follow({x=3741,y=454,platform=27},
    {character_id=12,name="Owner",x=3638,y=394,on_ground=true},27)
assert(left_action.kind=="move" and left_action.platform==29)
local left_step=assert(terrain.plan(step_graph,27,left_action.platform,{speed=125,max_jump_height=77.00625}))
assert(#left_step==1 and left_step[1].kind=="jumpup"
    and left_step[1].directional_launch.direction=="left",
    "the nearby raised step must use its real platform and direct left approach")
local right_action=step_follow({x=3500,y=394,platform=29},
    {character_id=12,name="Owner",x=3646,y=454,on_ground=true},29)
assert(right_action.kind=="move" and right_action.platform==27)
local right_step=assert(terrain.plan(step_graph,29,right_action.platform,{speed=125,max_jump_height=77.00625}))
assert(#right_step==1 and right_step[1].kind=="drop"
    and right_step[1].destination>right_step[1].x,
    "leaving the step must use the direct right approach instead of a map detour")
local unknown_step=step_follow({x=3741,y=454,platform=27},
    {character_id=12,name="Owner",x=3638,y=424,on_ground=true},29)
assert_wait(unknown_step,"target_platform_unknown")

-- Exercise the real follow -> plan -> mover pipeline with disconnected platforms.
local raw_plan, raw_poll, raw_publish, raw_game = terrain.plan, io_module.poll, io_module.publish, game
local plans, inputs = 0, {}
terrain.plan = function(...)
    plans = plans + 1
    return raw_plan(...)
end
io_module.poll = function() return {} end
io_module.publish = function() return true end
local owner = {character_id = 12, x = 275, y = 160}
local navigation = dofile("bot/test/fixtures/synthetic.lua").navigation
ctx = context({owner})
ctx.state.bot = { behavior_kind = "follow", target = "12", config = {metrics_enabled = 0}}
ctx.scene = {terrain = {status = "available", navigation = navigation}}
-- Start on the wide platform 1, remove outgoing edges, and place the owner on 4.
navigation.candidates = {walk = {}, step = {}, jumpup = {}, drop = {}, rope = {}}
ctx.game.character = {x = 1, y = 100, on_ground = true, hp = 50, max_hp = 50, mp = 10, max_mp = 10,
    movement = {max_speed = 100, max_jump_height = 50}}
ctx.game.world = {ready = true, map_id = 102000000, scene_generation = 1}
ctx.game.inventory = {items = {}}
ctx.game.player = {status = function() return {slots = {item = {}}, held = {}} end,
    move = function(dir) if dir then inputs[#inputs + 1] = dir end; return true end,
    jump = function(held) assert(held == false); return true end,
    skill = function(id) assert(id == nil); return true end}
game = ctx.game
local main_file = assert(io.open("bot/legacy/main.lua"))
local main_tick = assert(load(main_file:read("*a") .. "\nreturn main", "bot/legacy/main.lua"))()
main_file:close()
-- R5：follow 相位由插件主机会话执行；主控只保留 travel/selector 等过渡动作。
-- 行为相位契约在本文件里通过共享夹具直接驱动，主控 travel 切换单独用 main_tick。
local phase_frame = dofile("bot/legacy/test/fixtures/phase_frame.lua")
local function follow_tick(context) phase_frame.follow(context) end
-- Summon travel failure survives the transition to idle and reaches the mode event.
local travel_module = require("legacy.lib.travel")
local old_travel_step, old_travel_stop = travel_module.step, travel_module.stop
travel_module.step = function() return "failed", "downjump_unavailable" end
travel_module.stop = function() end
ctx.state = {bot={ phase = "travel",target="12",config={metrics_enabled=0}},travel={}}
ctx.game.player.stop=function() end
events = {}
main_tick(ctx)
assert(mode_of(ctx.state.bot)=="idle" and ctx.state.bot.last_error=="summon_downjump_unavailable",
    "summon failure survives idle transition")
local found_failure=false
for _,ev in ipairs(events) do
    if ev.kind=="mode" and ev.data.reason=="summon_downjump_unavailable" then found_failure=true end
end
assert(found_failure, "mode event reports summon failure")
travel_module.step,travel_module.stop=old_travel_step,old_travel_stop
ctx.state = {bot={ behavior_kind = "follow",target="12",config={metrics_enabled=0}}}
events = {}
for now = 0, 31 do
    ctx.tick.time = now
    owner.x = now % 2 == 0 and 275 or 290
    follow_tick(ctx)
    assert(mode_of(ctx.state.bot) == "follow" and ctx.state.bot.last_error == "no_path",
        "no path must retain follow mode and report the reason")
    assert(#inputs == 0 and plans == 1, "do not move or replan for the same unreachable platform")
    if now == 0 then
        assert(#events == 2 and events[1].data.reason == "no_path"
            and events[2].data.reason == "owner_platform_unreachable")
    end
end
assert(#events == 3 and events[3].data.reason == "owner_platform_unreachable", "throttle the wait event")
ctx.game.world.scene_generation = 2
follow_tick(ctx)
assert(plans == 2 and #inputs == 0, "a new scene generation must recheck the same platform pair")
owner.x, owner.y = 98, 100
follow_tick(ctx)
assert(plans == 3 and inputs[1] == "right", "follow must resume walking when the owner returns to platform 1")
assert(mode_of(ctx.state.bot) == "follow")
-- An empty cross-platform result must also stop the old walk, not signal arrival.
terrain.plan = function() plans = plans + 1; return {} end
owner.x, owner.y, ctx.tick.time = 275, 160, 62
follow_tick(ctx)
assert(plans == 4 and #inputs == 1 and ctx.state.mover.status == "done" and ctx.state.path_target == nil)
assert(events[#events].data.reason == "owner_platform_unreachable" and ctx.state.bot.last_error == "no_path")
-- A failed edge is excluded from the next plan, and no-path waits without retrying.
local move = require("lib.move")
local raw_step = move.step
local failed_edge = {kind = "drop", from = 1, to = 4, x = 50, destination = 275, rise = -60}
local planned_blocked = {}
terrain.plan = function(_, _, _, options)
    planned_blocked[#planned_blocked + 1] = options.blocked
    if options.blocked["1:4:drop"] then return nil, "no_path" end
    return {failed_edge}
end
move.step = function(mover)
    mover.status = "failed"
    return "failed", "timeout"
end
ctx.state = {bot = { behavior_kind = "follow", target = "12", config = {metrics_enabled = 0}}}
ctx.tick.time = 100
owner.x, owner.y = 275, 160
events = {}
follow_tick(ctx)
assert(ctx.state.follow_blocked["1:4:drop"] and ctx.state.path_target == nil,
    "a failed edge must be blocked and its active target cleared")
assert(ctx.state.bot.last_error == "timeout" and events[#events].data.reason == "timeout")
ctx.tick.time = 101
follow_tick(ctx)
assert(#planned_blocked == 2 and planned_blocked[2]["1:4:drop"], "retry must exclude the failed edge")
assert(ctx.state.follow_unreachable and ctx.state.bot.last_error == "no_path")
assert(events[#events - 1].data.reason == "no_path"
    and events[#events - 1].data.attempted_edges["1:4:drop"])
ctx.tick.time = 102
follow_tick(ctx)
assert(#planned_blocked == 2 and mode_of(ctx.state.bot) == "follow", "unreachable pair must wait without replanning")
ctx.game.world.scene_generation = 3
ctx.tick.time = 103
follow_tick(ctx)
assert(#planned_blocked == 3 and not planned_blocked[3]["1:4:drop"],
    "a new scene must discard failed edges and retry the pair")
move.step = raw_step

-- Starting in air or on a rope must wait for grounded observation before planning.
ctx.state = {bot = { behavior_kind = "follow", target = "12", config = {metrics_enabled = 0}}}
ctx.game.character.on_ground = false
ctx.tick.time = 200
local before_plans, before_inputs = #planned_blocked, #inputs
events = {}
follow_tick(ctx)
assert(#planned_blocked == before_plans and #inputs == before_inputs)
assert(ctx.state.bot.last_error == "character_not_grounded" and events[#events].data.reason == "character_not_grounded")
ctx.tick.time = 201
follow_tick(ctx)
assert(#events == 1 and #planned_blocked == before_plans, "airborne wait should not spam or plan")
ctx.tick.time = 202
follow_tick(ctx)
assert(ctx.state.bot.last_error == "follow_ground_timeout" and events[#events].data.reason == "follow_ground_timeout")
ctx.game.character.on_ground = true
ctx.tick.time = 203
move.step = function() return "running" end
follow_tick(ctx)
assert(#planned_blocked == before_plans + 1 and ctx.state.follow_air_since == nil,
    "landing must resume planning and clear the airborne timer")
move.step = raw_step

-- Exercise rope recovery through the real follow tick, including actual input release.
local rope_navigation = dofile("bot/test/fixtures/synthetic.lua").navigation
rope_navigation.platforms = {
    {index = 1, left = 115, right = 150, open_left = true, open_right = true, segments = {115, 150, 115, 115}},
    {index = 2, left = 260, right = 300, open_left = true, open_right = true, segments = {260, 300, 160, 160}},
}
rope_navigation.ropes = {{index = 1, x = 100, y1 = 50, y2 = 160, platforms = {}}}
rope_navigation.walls = {}
rope_navigation.candidates = {walk = {}, step = {}, jumpup = {}, drop = {}, rope = {}}
ctx.scene.terrain.navigation = rope_navigation
owner.x, owner.y = 275, 160
local commands = {}
ctx.game.player.move = function(dir) commands[#commands + 1] = dir or "release_move"; return true end
ctx.game.player.skill = function(id) assert(id == nil); commands[#commands + 1] = "release_skill"; return true end
ctx.game.player.jump = function(held) commands[#commands + 1] = held == false and "release_jump" or "jump"; return true end
local function rope_case(x, y, physics, walls, platform)
    ctx.game.world.scene_generation = ctx.game.world.scene_generation + 1
    ctx.state = {bot = { behavior_kind = "follow", target = "12", config = {metrics_enabled = 0}}}
    ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = x, y, false
    ctx.game.character.physics = physics
    rope_navigation.walls = walls or {}
    rope_navigation.platforms[1].left = platform and platform.left or 115
    rope_navigation.platforms[1].right = platform and platform.right or 150
    rope_navigation.platforms[1].segments = platform and platform.segments or {115, 150, 115, 115}
    commands, events = {}, {}
end
local function at(now)
    ctx.tick.time = now
    follow_tick(ctx)
end
local function count_command(command)
    local count = 0
    for _, value in ipairs(commands) do if value == command then count = count + 1 end end
    return count
end

rope_case(100, 100, {velocity = {}})
at(300); at(300.1)
assert(count_command("down") == 0, "observe stationary rope before pressing down")
at(300.2)
assert(count_command("down") == 1 and count_command("jump") == 0, "stationary rope must start by pressing down")
at(301.25)
assert(commands[#commands] == "right" and count_command("jump") == 0,
    "safe nearby platform requires a direction tick before jumping")
at(301.3)
assert(commands[#commands] == "jump", "jump after preholding the safe direction")
at(301.61)
assert(commands[#commands] == "release_jump", "release jump after flight begins")
ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = 125, 115, true
local planned_before_landing = #planned_blocked
at(301.7)
assert(#planned_blocked == planned_before_landing + 1, "landing must resume follow planning")

-- Unknown grounding and vertical velocity still permit bounded rope recovery.
rope_case(100, 100, {velocity = {}})
ctx.game.character.on_ground = nil
at(320); at(320.2)
assert(count_command("down") == 1 and ctx.state.follow_rope_exit,
    "stationary unknown-ground observation near a rope must start descent")
at(321.3); at(321.4); at(326.2)
assert(ctx.state.bot.last_error == "follow_ground_timeout", "unknown-ground recovery must remain bounded")

-- Descent progress extends the down phase, and an observable velocity signals detachment.
rope_case(100, 100, {velocity = {}})
at(350); at(350.2)
ctx.game.character.y = 104
at(351.0); at(351.8)
assert(count_command("down") >= 2 and count_command("jump") == 0,
    "descent progress must reset the no-progress interval")
ctx.game.character.physics.velocity.y = 10
at(351.9)
assert(commands[#commands] == "release_move", "known velocity after descent must release down")
ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = 125, 115, true
planned_before_landing = #planned_blocked
at(352.0)
assert(#planned_blocked == planned_before_landing + 1 and count_command("jump") == 0,
    "descending off the rope and landing resumes planning without a jump")

-- Motion, known vertical velocity, or absence from the rope must not trigger recovery.
for _, sample in ipairs({
    {x = 111, y = 100, physics = {velocity = {}}},
    {x = 100, y = 170, physics = {velocity = {}}},
    {x = 100, y = 100, physics = {velocity = {y = 0}}},
}) do
    rope_case(sample.x, sample.y, sample.physics)
    at(400); at(400.2); at(401.4)
    assert(count_command("down") == 0 and count_command("jump") == 0, "non-rope observations must not issue recovery input")
end
rope_case(100, 100, {velocity = {}})
at(410); ctx.game.character.y = 103; at(410.2); at(411.4)
assert(count_command("down") == 0 and count_command("jump") == 0, "moving observations must not be mistaken for a stationary rope")

-- No nearby safe landing or an intervening wall must never cause a blind jump.
for _, case in ipairs({
    {platform = {left = 145, right = 180, segments = {145, 180, 115, 115}}},
    {walls = {110, 80, 140}},
    {platform = {left = 115, right = 150, segments = {115, 150, 90, 90}}},
}) do
    rope_case(100, 100, {velocity = {}}, case.walls, case.platform)
    at(500); at(500.2); at(501.3)
    assert(count_command("down") > 0 and count_command("jump") == 0, "unsafe landing must not be attempted")
    assert(ctx.state.bot.last_error == "follow_ground_timeout", "unsafe escape must report failure")
    local downs = count_command("down")
    at(507); at(508)
    assert(count_command("down") == downs and count_command("jump") == 0, "failure must not repeat until landing or scene change")
end

rope_case(100, 100, {velocity = {}})
at(600); at(600.2); at(601.3); at(601.4)
at(606.1)
assert(ctx.state.bot.last_error == "follow_ground_timeout" and commands[#commands - 1] == "release_move"
    and commands[#commands] == "release_jump", "flight timeout must release all inputs")
local jumps = count_command("jump")
at(607)
assert(count_command("jump") == jumps, "timed out jump must not be repeated")
rope_case(100, 100, {velocity = {}})
at(700); at(700.2)
ctx.game.world.scene_generation = ctx.game.world.scene_generation + 1
at(700.3)
assert(count_command("release_move") >= 2 and count_command("release_jump") >= 1,
    "scene change during rope recovery must release inputs")


-- The live map capture is static geometry, not evidence of a live movement result.
local map104 = dofile("bot/test/fixtures/map_104040000.lua")
local graph104 = assert(terrain.build(map104))
local from = assert(terrain.platform_at(graph104, 652, 215, 70))
local target = assert(terrain.platform_at(graph104, 1049, -687, 70))
assert(from == 1 and target == 20)
local map_edges = assert(raw_plan(graph104, from, target, {speed = 125, max_jump_height = 77}))
assert(map_edges[1].kind == "rope_grab" and map_edges[1].rope_index == 4
    and map_edges[1].x == 675 and map_edges[1].grab_y == 143,
    "the recorded positions plan a rope4 grab, not a proven execution outcome")
assert(terrain.platform_at(graph104, 675, -18, 70) == 6,
    "rope position may project onto a platform despite being airborne")

-- A controlled mover failure must carry actionable geometry and remain throttled.
local move_module = require("lib.move")
local real_step, real_update = move_module.step, follow.update
follow.update = function() return {kind = "move", x = 275, y = 160, stop_distance = 40} end
terrain.plan = function() return {{kind = "rope_grab", from = 1, to = 47, x = 675,
    destination = 675, rope_index = 4, grab_y = 143}} end
move_module.step = function(m)
    m.phase, m.status = "grab", "failed"
    return "failed", "rope_grab_failed"
end
ctx.state = {bot = { behavior_kind = "follow", target = "12", config = {metrics_enabled = 0}}}
ctx.scene.terrain.navigation = dofile("bot/test/fixtures/synthetic.lua").navigation
ctx.game.world.scene_generation = 2
ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = 1, 100, true
ctx.game.character.physics = {velocity = {x = 4, y = -8}}
ctx.tick.time = 100
local mark = #events
follow_tick(ctx)
assert(events[#events].kind == "follow/move_failure" and #events == mark + 2)
local detail = events[#events].data
assert(detail.reason == "rope_grab_failed" and detail.phase == "grab" and detail.edge_index == 1
    and detail.edge_from == 1 and detail.edge_to == 47 and detail.edge_kind == "rope_grab"
    and detail.edge_x == 675 and detail.edge_destination == 675 and detail.rope_index == 4
    and detail.x == 1 and detail.y == 100 and detail.on_ground == true
    and detail.velocity_x == 4 and detail.velocity_y == -8 and detail.scene_generation == 2)
ctx.tick.time = 101
mark = #events
follow_tick(ctx)
assert(#events == mark + 1 and events[#events].kind == "error", "diagnostic must be throttled")
ctx.tick.time = 110
mark = #events
follow_tick(ctx)
assert(#events == mark + 2 and events[#events].kind == "follow/move_failure")
move_module.step, follow.update = real_step, real_update

-- A running rope edge owns movement until it finishes, even when follow changes its mind.
local real_stop, real_set_path = move_module.stop, move_module.set_path
local step_calls, stop_calls, set_calls, plan_calls
local next_action
follow.update = function() return next_action end
terrain.plan = function()
    plan_calls = plan_calls + 1
    return {{kind = "walk", from = 1, to = 4, x = 1, destination = 275}}
end
move_module.step = function() step_calls = step_calls + 1; return "running" end
move_module.stop = function() stop_calls = stop_calls + 1 end
move_module.set_path = function() set_calls = set_calls + 1; return true end
for _, case in ipairs({
    {kind = "rope_grab", airborne = true, protect = true},
    {kind = "rope_climb", airborne = true, protect = true},
    {kind = "rope_leave", airborne = true, protect = true},
    {kind = "walk", airborne = true},
    {kind = "rope_climb", airborne = false},
}) do
    for _, decision in ipairs({"move", "wait"}) do
        ctx.state = {bot = { behavior_kind = "follow", target = "12", config = {metrics_enabled = 0}}}
        ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = 1, 100, true
        next_action = {kind = "wait", reason = "deadband"}
        step_calls, stop_calls, set_calls, plan_calls = 0, 0, 0, 0
        follow_tick(ctx) -- Build the graph before installing an already-running mover.
        local edge = {kind = case.kind, from = 1, to = 4, x = 1, destination = 275}
        local mover = {status = "running", edges = {edge}, index = 1}
        local target = {platform = 4, scene_generation = ctx.game.world.scene_generation, x = 100, y = 160}
        ctx.state.mover, ctx.state.path_target = mover, target
        ctx.game.character.on_ground = not case.airborne
        next_action = decision == "move" and {kind = "move", x = 275, y = 160, stop_distance = 40}
            or {kind = "wait", reason = "deadband"}
        step_calls, stop_calls, set_calls, plan_calls = 0, 0, 0, 0
        follow_tick(ctx)
        local label = case.kind .. "/" .. decision .. (case.airborne and "/air" or "/ground")
        if case.protect then
            assert(step_calls == 1 and stop_calls == 0 and set_calls == 0 and plan_calls == 0, label)
            assert(ctx.state.mover == mover and ctx.state.path_target == target and not ctx.state.follow_rope_exit, label)
        elseif decision == "wait" then
            assert(stop_calls == 1 and step_calls == 0 and ctx.state.path_target == nil, label)
        else
            assert(plan_calls == 1 and set_calls == 1 and step_calls == 1, label)
        end
    end
end
move_module.step, move_module.stop, move_module.set_path, follow.update = real_step, real_stop, real_set_path, real_update
terrain.plan, io_module.poll, io_module.publish, game = raw_plan, raw_poll, raw_publish, raw_game
io_module.event = saved_event
print("follow tests ok")
