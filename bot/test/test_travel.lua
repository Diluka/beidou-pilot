package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local terrain, move = require("lib.terrain"), require("lib.move")
local travel = require("lib.travel")
local original_build, original_at, original_plan = terrain.build, terrain.platform_at, terrain.plan
local original_portal_stands = terrain.portal_stands
terrain.portal_stands = function(g, x, y)
    if g.platforms then return original_portal_stands(g, x, y) end
    local index = terrain.platform_at(g, x, y)
    return index and {{index=index,x=x}} or {}
end
local original_new, original_set, original_step = move.new, move.set_path, move.step
local io_module
for i=1,math.huge do
    local name,value=debug.getupvalue(travel.step,i)
    if not name then break end
    if name=="io_module" then io_module=value;break end
end
local original_event = io_module.event
local captured_events = {}
io_module.event = function(_,kind,data) captured_events[#captured_events+1]={kind=kind,data=data};return true end
local graph = {model = {stand_height = 20}}
local plans, steps, commands = 0, 0, {}
terrain.build = function() return graph end
terrain.platform_at = function(_, x) return x < 50 and 1 or 2 end
terrain.plan = function(_, _, _, options)
    assert(options.drop_policy == "conservative", "portal travel opts into conservative drop policy")
    plans = plans + 1
    if options.blocked["1:2"] then return nil, "no_path" end
    return {{from = 1, to = 2}}
end
move.new = function() return {} end
move.set_path = function(mover, edges) mover.edges, mover.index = edges, 1; return true end
move.step = function(mover)
    steps = steps + 1
    mover.last_failure = {kind="drop", from=1, to=2, x=10, destination=20, rise=40,
        provenance="native_drop",phase="wait",attempts=2,source_left=0,source_right=50,
        target_left=50,target_right=120,launch_x=10,launch_y=60,launch_speed=80,
        launch_source="airborne_observation",launch_min_speed=40,launch_velocity_x=80,launch_velocity_y=0,
        landing_x=15,landing_y=100,landing_platform=1,landing_distance=.5,landing_ambiguous=false,
        landing_candidates={{index=1,distance=.5}},on_ground=true,velocity_x=0,velocity_y=0}
    return "failed", "move_failed"
end
local held = {x=nil, y=nil, jump=false}
local p = {
    stop = function() held.x,held.y,held.jump=nil,nil,false; commands[#commands + 1] = "stop" end,
    move = function(dir, axis)
        if dir == nil then
            if axis == nil or axis == "x" then held.x=nil end
            if axis == nil or axis == "y" then held.y=nil end
        elseif dir == "left" or dir == "right" then held.x=dir else held.y=dir end
        commands[#commands + 1] = dir; return true
    end,
    jump = function(value) held.jump = value ~= false; commands[#commands + 1] = value == false and "jump_release" or "jump"; return true end,
    skill = function() error("navigation must not clear the attack slot to release jump") end,
}
local ctx = {tick = {time = 0}, scene = {terrain = {status = "available", navigation = {}}},
    game = {player = p, character = {movement = {}, velocity = {x=0}}, log = function() end}}
local world = {ready = true, map_id = 1, scene_generation = 1, character = {x = 0, y = 0, on_ground = true}}
local state = {legs = {{map = 1, portal = "out", x = 100, y = 0}}, goal = 2}
local status, reason, event = travel.step(state, ctx, world)
assert(status == "running" and event.kind == "plan")
status, reason, event = travel.step(state, ctx, world)
assert(status == "failed" and reason == "move_failed" and event.edge.kind == "drop"
    and event.edge.from == 1 and event.edge.to == 2 and event.edge.landing_x == 15
    and plans == 1 and steps == 1 and commands[#commands] == "stop",
    "a failed mover edge must stop and report details without retrying")
local failure_event=captured_events[#captured_events]
assert(failure_event.kind=="travel/edge_failed" and failure_event.data.edge_kind=="drop"
    and failure_event.data.edge_from==1 and failure_event.data.edge_to==2
    and failure_event.data.edge_provenance=="native_drop" and failure_event.data.phase=="wait"
    and failure_event.data.source_left==0 and failure_event.data.target_right==120
    and failure_event.data.launch_x==10 and failure_event.data.launch_speed==80
    and failure_event.data.launch_source=="airborne_observation"
    and failure_event.data.launch_min_speed==40 and failure_event.data.landing_platform==1
    and failure_event.data.landing_distance==.5 and failure_event.data.landing_ambiguous==false
    and #failure_event.data.landing_candidates==1
    and failure_event.data.expected_platform==2 and failure_event.data.actual_platform==1
    and failure_event.data.on_ground==true and failure_event.data.velocity_x==0,
    "travel/edge_failed must expose stable structured edge diagnostics")

local suspended = travel.new({{map = 1, portal = "out", x = 100, y = 0}}, 2)
suspended.started, suspended.portal_wait = 1, 5
suspended.mover = {jump_held=true}; held.x="right"; held.jump=true
ctx.tick.time = 7
travel.suspend(suspended, ctx, true)
assert(held.x == nil and held.y == nil and not held.jump, "suspension releases its navigation jump and axes")
ctx.tick.time = 17
status, reason = travel.step(suspended, ctx, world)
assert(status == "running" and reason == nil and suspended.suspended_at == nil
    and suspended.started == 11 and suspended.portal_wait == 15,
    "resident suspension time must not consume a pending portal confirmation timeout")

-- Retry bounded failing drop/horizontal edges, only after a grounded
-- observation; never blacklist other edge kinds or blindly walk.
local retry_plans,retry_failure=0,"timeout"
terrain.plan=function(_,from,_,options)
    retry_plans=retry_plans+1
    if retry_plans==1 then return {{kind="drop",from=1,to=2}} end
    assert(options.blocked["1:2:drop"] and from==1)
    return {{kind="horizontal_jump",from=1,to=2}}
end
move.step=function(mover)
    mover.last_failure={kind=mover.edges[mover.index].kind,from=1,to=2}
    return "failed",retry_failure
end
world.character={x=0,y=0,on_ground=true};ctx.tick.time=1
local retry_state=travel.new({{map=1,portal="out",x=100,y=0}},2)
travel.step(retry_state,ctx,world)
status,reason,event=travel.step(retry_state,ctx,world)
assert(status=="running" and event.kind=="edge/retry" and event.blocked=="1:2:drop")
local retry_event=captured_events[#captured_events]
assert(retry_event.kind=="travel/edge_failed" and retry_event.data.blocked=="1:2:drop"
    and retry_event.data.attempt==1 and retry_event.data.expected_platform==2)
world.character.on_ground=false;ctx.tick.time=1.5
assert(travel.step(retry_state,ctx,world)=="running" and retry_plans==1)
world.character.on_ground=true;ctx.tick.time=1.6
assert(travel.step(retry_state,ctx,world)=="running" and retry_plans==2)
status,reason,event=travel.step(retry_state,ctx,world)
assert(status=="running" and event.blocked=="1:2:horizontal_jump" and retry_state.edge_retries==2)
retry_failure="no_progress"
retry_state.edge_retries=4
terrain.plan=function() retry_plans=retry_plans+1; return {{kind="drop",from=2,to=3}} end
travel.step(retry_state,ctx,world)
status,reason=travel.step(retry_state,ctx,world)
assert(status=="failed" and reason=="no_progress" and retry_state.edge_retries==4)

-- #616 replay: one real grab failed, then a different grab never launched
-- because the character left its source. Use the reported platform IDs as
-- observation stubs; historical IDs need not match the current map fixture.
do
    local plans_from = {}
    terrain.platform_at = function(_, x)
        return ({[1400]=70, [1500]=71, [631]=103, [1984]=17})[x]
    end
    terrain.plan = function(_, from, target, options)
        plans_from[#plans_from+1] = from
        assert(target == 17)
        if from == 70 then return {{kind="rope_grab",from=70,to=235}} end
        assert(options.blocked["70:235:rope_grab"] and not options.blocked["70:235"]
            and not options.blocked["71:203:rope_grab"] and not options.blocked["71:203"])
        if from == 71 then return {{kind="rope_grab",from=71,to=203}} end
        assert(from == 103)
        return {{kind="walk",from=103,to=17}}
    end
    move.step = function(mover)
        local edge = mover.edges[mover.index]
        if edge.from == 70 then
            mover.last_failure={kind=edge.kind,from=edge.from,to=edge.to,phase="grab",grab_attempted=true}
            return "failed", "rope_grab_failed"
        end
        assert(edge.from == 71)
        mover.last_failure={kind=edge.kind,from=edge.from,to=edge.to,phase="directional_approach",
            on_ground=true,landing_platform=103,grab_attempted=false}
        return "failed", "rope_source_mismatch"
    end
    world.map_id, world.character, ctx.tick.time = 102000000, {x=1400,y=0,on_ground=true}, 1
    local rope_route=travel.new({{map=102000000,portal="in02",x=1984,y=-107}},102000003)
    assert(travel.step(rope_route,ctx,world)=="running" and plans_from[1]==70)
    status,reason,event=travel.step(rope_route,ctx,world)
    assert(status=="running" and event.kind=="edge/retry" and event.blocked=="70:235:rope_grab",
        "an attempted grab failure must use the same bounded recovery as other path edges")
    world.character,ctx.tick.time={x=1500,y=0,on_ground=true},1.1
    assert(travel.step(rope_route,ctx,world)=="running" and plans_from[2]==71)
    world.character,ctx.tick.time={x=631,y=598,on_ground=true},1.2
    status,reason,event=travel.step(rope_route,ctx,world)
    assert(status=="running" and event.kind=="edge/retry" and not event.blocked
        and rope_route.edge_retries==2 and commands[#commands]=="stop",
        "a different unattempted rope edge must not exhaust a portal retry or be blocked")
    ctx.tick.time=1.3
    assert(travel.step(rope_route,ctx,world)=="running" and plans_from[3]==103,
        "replan from the latest confirmed landing, not from the failed edge's source")
    world.map_id=1
end

-- A pre-submit source mismatch recovers only from a unique grounded projection,
-- and rechecks uniqueness on the recovery tick before planning.
do
    local prior_plan, prior_at, prior_step = terrain.plan, terrain.platform_at, move.step
    local function run_case(phase, grounded, submitted, ambiguous, retries, expect_retry)
        local plans, projection_ambiguous = 0, ambiguous
        terrain.platform_at = function(_, x, _, _, details)
            local index = x < 0 and 3 or x < 50 and 1 or 2
            if details then return index, {index=index, ambiguous=projection_ambiguous,
                candidates=projection_ambiguous and {{index=3},{index=4}} or {{index=index}}} end
            return index
        end
        terrain.plan = function(_, from, _, options)
            plans = plans + 1
            assert(next(options.blocked) == nil, "source mismatch must not block the edge")
            return {{kind="jumpup",from=from,to=2}}
        end
        move.step = function(mover)
            mover.last_failure={kind="jumpup",from=1,to=2,phase=phase,detail="source_mismatch",
                launch_source=submitted and "jump_command" or nil}
            return "failed","runup_unavailable"
        end
        local state=travel.new({{map=1,portal="out",x=100,y=0}},2)
        state.edge_retries=retries or 0
        ctx.tick.time=30
        world.map_id,world.character=1,{x=0,y=0,on_ground=true}
        assert(travel.step(state,ctx,world)=="running" and plans==1)
        world.character={x=-4,y=0,on_ground=grounded}
        local status=travel.step(state,ctx,world)
        if expect_retry then
            assert(status=="running" and state.edge_retries==(retries or 0)+1 and not state.blocked,
                "valid source mismatch should use bounded unblocked recovery")
            assert(plans==1, "no plan on the failure tick")
            projection_ambiguous=true
            ctx.tick.time=30.1
            assert(travel.step(state,ctx,world)=="running" and plans==1,
                "second-tick ambiguous projection must not plan")
            projection_ambiguous=false
            ctx.tick.time=30.2
            assert(travel.step(state,ctx,world)=="running" and plans==2,
                "replan after a unique grounded projection is confirmed")
        else
            assert(status=="failed" and plans==1 and (state.edge_retries or 0)==(retries or 0),
                "invalid source mismatch must not recover")
        end
    end
    run_case("directional_prepare",true,false,false,0,true)
    run_case("directional_runup",true,false,false,0,true)
    run_case("directional_prepare",false,false,false,0,false)
    run_case("directional_prepare",true,true,false,0,false)
    run_case("directional_prepare",true,false,true,0,false)
    run_case("directional_runup",true,false,false,4,false)
    terrain.plan,terrain.platform_at,move.step=prior_plan,prior_at,prior_step
end

-- An interrupted runup did not launch. Wait for the actual landing, then reuse
-- the edge if the new route still needs it; it has not been shown impassable.
terrain.platform_at = function(_, x) return x < 0 and 3 or x < 50 and 1 or 2 end
local plan_from
terrain.plan = function(_, from, _, options)
    plan_from = from
    assert(next(options.blocked) == nil)
    local path = {{kind = "jumpup", from = 1, to = 2}}
    if from == 3 then table.insert(path, 1, {kind = "walk", from = 3, to = 1}) end
    return path
end
move.step = function(mover)
    mover.last_failure = {kind = "jumpup", from = 1, to = 2, detail = "runup_airborne"}
    return "failed", "runup_unavailable"
end
ctx.tick.time = 3
world.character = {x = 0, y = 0, on_ground = true}
retry_state = travel.new({{map = 1, portal = "out", x = 100, y = 0}}, 2)
assert(travel.step(retry_state, ctx, world) == "running" and plan_from == 1)
world.character = {x = -4, y = -8, on_ground = false}
status, reason, event = travel.step(retry_state, ctx, world)
assert(status == "running" and event.kind == "edge/retry" and not event.blocked
    and retry_state.edge_retries == 1 and commands[#commands] == "stop")
assert(captured_events[#captured_events].data.jump_submitted == false
    and not captured_events[#captured_events].data.interruption_evidence)
ctx.tick.time = 4
assert(travel.step(retry_state, ctx, world) == "running" and plan_from == 1 and commands[#commands] == "stop")
world.character.on_ground = true
assert(travel.step(retry_state, ctx, world) == "running" and plan_from == 3)
assert(retry_state.mover.edges[1].from == 3 and retry_state.mover.edges[2].kind == "jumpup")
retry_state.mover.index = 2
retry_state.edge_retries = 4
world.character.on_ground = false
status, reason = travel.step(retry_state, ctx, world)
assert(status == "failed" and reason == "runup_unavailable" and commands[#commands] == "stop")

-- Run real mover and travel against the same landing twice: only the jump
-- with an observed post-submission HP decrease may keep the failed edge.
do
    local prior_plan, prior_at, prior_build = terrain.plan, terrain.platform_at, terrain.build
    local prior_step, prior_new, prior_set = move.step, move.new, move.set_path
    local prior_game, prior_character = _G.game, ctx.game.character
    local prior_time, prior_tick = ctx.tick.time, ctx.tick.index
    terrain.platform_at = original_at
    move.step, move.new, move.set_path = original_step, original_new, original_set
    _G.game = ctx.game
    ctx.game.character = {movement={max_speed=125,max_jump_height=77},physics={velocity={x=0,y=0}}}
    local velocity = ctx.game.character.physics.velocity
    local model = dofile("bot/test/fixtures/map_10000.lua").navigation.model
    for _, kind in ipairs({"horizontal_jump", "jumpup"}) do
        local target_left, target_y = 40, 0
        if kind == "jumpup" then target_left,target_y = 20,-60 end
        local fixture = assert(original_build({model=model,terrain_left=-100,terrain_right=100,
            platforms={
                {index=1,left=-100,right=20,open_left=true,open_right=true,segments={-100,20,0,0}},
                {index=2,left=target_left,right=100,open_left=true,open_right=true,
                    segments={target_left,100,target_y,target_y}},
            },walls={},ropes={},candidates={walk={},step={},drop={},rope={},
                jumpup=kind == "jumpup" and {1,2,14,30,60} or {}}}))
        local planned = assert(original_plan(fixture,1,2,{speed=125,max_jump_height=77}))[1]
        assert(planned.kind == kind and planned.directional_launch, "expected " .. kind .. ", got " .. planned.kind)
        local key = "1:2:" .. kind
        local replans = 0
        terrain.build = function() return fixture end
        terrain.plan = function(_, from, to, options)
            replans = replans + 1
            assert(from == 1 and to == 2, "replan must start from the confirmed source landing")
            if options.blocked[key] then return nil,"no_path" end
            return {planned}
        end
        for _, interrupted_limit in ipairs({1, 5}) do
            local w = {ready=true,map_id=1,scene_generation=1,character={x=0,y=0,hp=100,on_ground=true}}
            local route = travel.new({{map=1,portal="out",x=80,y=target_y}},2)
            local c = w.character
            local function frame()
                ctx.tick.time, ctx.tick.index = ctx.tick.time+.03,(ctx.tick.index or 0)+1
                return travel.step(route,ctx,w)
            end
            assert(frame() == "running") -- plan before executing the edge
            for n=1,interrupted_limit == 1 and 2 or 5 do
                local interrupted = n <= interrupted_limit
                local before, after = c.hp - 1, c.hp - 14
                assert(frame() == "running") -- directional prepare
                c.hp = before -- prelaunch loss is not evidence for this jump
                c.x, velocity.x = planned.directional_launch.start_x, 0
                assert(frame() == "running" and not held.jump)
                assert(frame() == "running" and not held.jump)
                c.x, velocity.x = planned.directional_launch.launch_x, 125
                assert(frame() == "running" and held.jump)
                c.x,c.y,c.on_ground = 10,-30,false
                if interrupted then c.hp = after end
                assert(frame() == "running")
                if interrupted then c.hp = before end -- retain evidence despite recovery
                c.x,c.y,c.on_ground,velocity.x = 0,0,true,0
                local result, failure, recovery = frame()
                local data = captured_events[#captured_events].data
                assert(data.jump_submitted == true and data.expected_platform == 2
                    and data.actual_platform == 1 and data.landing_x == 0 and data.landing_y == 0)
                assert(not held.jump and held.x == nil and held.y == nil, "stop before replanning")
                if interrupted then
                    local evidence = data.interruption_evidence
                    assert(evidence.kind == "hp_decrease" and evidence.hp_before == before and evidence.hp_after == after)
                    assert(not data.blocked and not route.blocked)
                    if n == 5 then
                        assert(result == "failed" and failure == "jump_recovery_exhausted" and route.edge_retries == 4)
                    else
                        assert(result == "running" and recovery.kind == "edge/retry" and recovery.attempt == n)
                        local plans_before_contact = replans
                        c.on_ground = false
                        assert(frame() == "running" and replans == plans_before_contact and held.x == nil)
                        c.on_ground = true
                        assert(frame() == "running" and replans == plans_before_contact + 1)
                    end
                else
                    assert(result == "running" and recovery.blocked == key and data.blocked == key
                        and not data.interruption_evidence, "without in-flight HP loss the same landing still excludes the edge")
                    result, failure = frame()
                    assert(result == "failed" and failure == "no_path", "a stable failure must not repeat the excluded edge")
                end
            end
        end
    end
    move.step, move.new, move.set_path = prior_step, prior_new, prior_set
    terrain.plan, terrain.platform_at, terrain.build = prior_plan, prior_at, prior_build
    _G.game, ctx.game.character = prior_game, prior_character
    ctx.tick.time, ctx.tick.index = prior_time, prior_tick
end

-- Captured 106010000: already climbing, then knocked off the rope axis.
terrain.platform_at = function(_, x) return x == 1000 and 4 or x >= 620 and 3 or 1 end
terrain.plan = function(_, from, _, options)
    plan_from = from
    assert(next(options.blocked) == nil)
    return from == 1 and {{kind = "rope_climb", from = 59, to = 58, x = 608}}
        or {{kind = "walk", from = 3, to = 4}}
end
move.step = function(mover)
    mover.last_failure = {kind = "rope_climb", from = 59, to = 58, phase = "climb"}
    return "failed", "rope_mismatch"
end
world.character = {x = 608, y = 169, on_ground = true}
retry_state = travel.new({{map = 1, portal = "out", x = 1000, y = 0}}, 2)
assert(travel.step(retry_state, ctx, world) == "running" and plan_from == 1)
world.character = {x = 631, y = 169, on_ground = false}
held.y = "up"
status, reason, event = travel.step(retry_state, ctx, world)
assert(status == "running" and event.kind == "edge/retry" and not event.blocked and held.y == nil)
ctx.tick.time = 4.2
assert(travel.step(retry_state, ctx, world) == "running" and plan_from == 1 and commands[#commands] == "stop")
world.character = {x = 744, y = 275, on_ground = true}
assert(travel.step(retry_state, ctx, world) == "running" and plan_from == 3)
terrain.platform_at = function(_, x) return x < 0 and 3 or x < 50 and 1 or 2 end

-- Captured 106010000: the walk-off goes right, but the first flight sample
-- is still well left of the lip and moving left/up. A normal failed crossing
-- must still exclude the edge; only a predeparture interruption may retain it.
for _, sample in ipairs({{1245, -139, -210, nil}, {1350, 125, 0, "6:3:drop"}}) do
    world.character = {x = 0, y = 0, on_ground = true}
    ctx.tick.time = 7
    retry_state = travel.new({{map = 1, portal = "out", x = 100, y = 0}}, 2)
    terrain.plan = function() return {{kind = "drop", from = 6, to = 3, x = 1336, destination = 1378.5}} end
    move.step = function(mover)
        mover.last_failure = {kind = "drop", from = 6, to = 3, launch_source = "airborne_observation",
            launch_x = sample[1], launch_velocity_x = sample[2], launch_velocity_y = sample[3]}
        return "failed", "landing_mismatch"
    end
    assert(travel.step(retry_state, ctx, world) == "running")
    status, reason, event = travel.step(retry_state, ctx, world)
    assert(status == "running" and event.kind == "edge/retry" and event.blocked == sample[4])
    assert(retry_state.edge_retries == 1 and commands[#commands] == "stop")
end

-- 6->3 can land on the confirmed platform past the mover's 20px target.
-- The expired recovery budget must not force an unnecessary return to 6.
terrain.platform_at = function(_, x) return x == 100 and 4 or x >= 50 and 3 or 6 end
terrain.plan = function(_, from, _, options)
    plan_from = from
    assert(next(options.blocked) == nil)
    return from == 6 and {{kind = "drop", from = 6, to = 3, x = 30, destination = 55}}
        or {{kind = "walk", from = 3, to = 4}}
end
move.step = function(mover)
    mover.last_failure = {kind = "drop", from = 6, to = 3, phase = "wait", landing_platform = 3}
    return "failed", "landing_mismatch"
end
world.character = {x = 0, y = 0, on_ground = true}
retry_state = travel.new({{map = 1, portal = "out", x = 100, y = 0}}, 2)
assert(travel.step(retry_state, ctx, world) == "running" and plan_from == 6)
retry_state.edge_retries = 4
world.character.x = 95
status, reason, event = travel.step(retry_state, ctx, world)
assert(status == "running" and event.kind == "edge/retry" and not event.blocked and commands[#commands] == "stop")
assert(travel.step(retry_state, ctx, world) == "running" and plan_from == 3 and retry_state.edge_retries == 4)

-- #658 replay: the same fully identified native drop may repeatedly land on
-- its expected platform just beyond the mover's 20px target. This repetition
-- has its own per-leg/per-generation bound and never consumes edge_retries.
do
    local prior_stands = terrain.portal_stands
    local function configure_drop(portals, edge_retries)
        local planned_from = {}
        local identity = {x = 600, destination = 626.5}
        ctx.scene.terrain.portals = portals
        terrain.portal_stands = function() return {{index = 21, x = 700}} end
        terrain.platform_at = function(_, x) return x < 580 and 17 or x < 680 and 20 or 21 end
        terrain.plan = function(_, from, _, options)
            planned_from[#planned_from + 1] = from
            assert(next(options.blocked) == nil, "same-platform drop recovery must not blacklist the edge")
            local drop = {kind = "drop", from = 17, to = 20, x = identity.x,
                destination = identity.destination, provenance = "native_drop"}
            if from == 20 then return {{kind = "walk", from = 20, to = 17}, drop} end
            return {drop}
        end
        move.step = function(mover)
            local edge = mover.edges[mover.index]
            if edge.kind == "walk" then mover.index = mover.index + 1; return "running" end
            mover.last_failure = {kind = "drop", from = 17, to = 20, phase = "wait",
                landing_x = 606, landing_platform = 20}
            return "failed", "landing_mismatch"
        end
        world.scene_generation = 1
        world.character = {x = 550, y = 0, on_ground = true}
        local route = travel.new({{map = 1, portal = "out", x = 700, y = 0}}, 2)
        route.edge_retries = edge_retries
        assert(travel.step(route, ctx, world) == "running" and planned_from[1] == 17)
        return route, planned_from, identity
    end
    local function prepare_next_drop(route, planned_from)
        world.character.x = 606
        assert(travel.step(route, ctx, world) == "running" and planned_from[#planned_from] == 20,
            "recovery must replan from the actual expected platform")
        world.character.x = 550
        assert(travel.step(route, ctx, world) == "running" and route.mover.index == 2,
            "the existing legal route may return to the same native drop")
    end

    local route, planned_from = configure_drop(nil, 4)
    local attempts = {}
    for attempt = 1, 5 do
        world.character.x = 606
        status, reason, event = travel.step(route, ctx, world)
        attempts[attempt] = {status = status, reason = reason,
            drop_attempt = event and event.drop_attempt, edge_retries = route.edge_retries}
        if attempt < 5 then prepare_next_drop(route, planned_from) end
    end
    assert(attempts[5].status == "failed" and attempts[5].reason == "drop_recovery_exhausted"
        and attempts[5].edge_retries == 4 and commands[#commands] == "stop",
        "the fifth identical native drop mismatch must stop after four independent recoveries")
    local exhausted_event = captured_events[#captured_events]
    assert(exhausted_event.kind == "travel/edge_failed"
        and exhausted_event.data.reason == "drop_recovery_exhausted"
        and exhausted_event.data.drop_attempt == 5,
        "exhaustion diagnostics must identify the bounded fifth observation")
    for attempt = 1, 4 do
        assert(attempts[attempt].status == "running" and attempts[attempt].drop_attempt == attempt
            and attempts[attempt].edge_retries == 4,
            "native drop repetition must be counted without changing the ordinary edge budget")
    end

    -- Four recoveries of one native drop identity do not consume the first
    -- recovery of a different from/to/x/destination identity.
    local identity
    route, planned_from, identity = configure_drop(nil, 4)
    for attempt = 1, 4 do
        world.character.x = 606
        status, reason, event = travel.step(route, ctx, world)
        assert(status == "running" and event.drop_attempt == attempt and route.edge_retries == 4)
        if attempt < 4 then prepare_next_drop(route, planned_from) end
    end
    identity.x, identity.destination = 601, 627.5
    prepare_next_drop(route, planned_from)
    world.character.x = 606
    status, reason, event = travel.step(route, ctx, world)
    assert(status == "running" and event.drop_attempt == 1 and route.edge_retries == 4,
        "a different native drop identity starts with its own first recovery")

    -- Suspending the same request must preserve its independent repetition
    -- count, otherwise each resident pause could revive the loop indefinitely.
    route, planned_from = configure_drop(nil)
    world.character.x = 606
    status, reason, event = travel.step(route, ctx, world)
    assert(status == "running" and event.drop_attempt == 1)
    local preserved_attempts = route.drop_recovery_attempts
    travel.suspend(route, ctx, false)
    assert(route.drop_recovery_attempts == preserved_attempts)
    prepare_next_drop(route, planned_from)
    world.character.x = 606
    status, reason, event = travel.step(route, ctx, world)
    assert(status == "running" and event.drop_attempt == 2,
        "the same identity continues counting after suspension")
    local stopped = configure_drop(nil)
    world.character.x = 606
    status, reason, event = travel.step(stopped, ctx, world)
    assert(status == "running" and event.drop_attempt == 1 and stopped.drop_recovery_attempts)
    travel.stop(stopped, ctx)
    assert(not stopped.drop_recovery_attempts, "explicit stop clears the independent repetition count")

    -- A new scene generation discards the old identity counts.
    world.scene_generation = 2
    status, reason = travel.step(route, ctx, world)
    assert(status == "running" and not route.drop_recovery_attempts and route.generation == 2)
    world.character.x = 550
    assert(travel.step(route, ctx, world) == "running" and route.mover.index == 2)
    world.character.x = 606
    status, reason, event = travel.step(route, ctx, world)
    assert(status == "running" and event.drop_attempt == 1 and not route.edge_retries,
        "the same identity starts fresh in a new scene generation")

    -- Confirming a portal advances the leg and clears the old leg's counts.
    route = configure_drop(nil)
    world.character.x = 606
    status, reason, event = travel.step(route, ctx, world)
    assert(status == "running" and event.drop_attempt == 1 and route.drop_recovery_attempts)
    route.portal_wait = ctx.tick.time
    world.map_id, world.scene_generation = 2, 2
    status, reason, event = travel.step(route, ctx, world)
    assert(status == "running" and event.kind == "portal/confirmed" and route.index == 2
        and not route.drop_recovery_attempts)
    world.map_id = 1

    -- Before any portal submission, exhaustion may use the existing bounded
    -- alternate-exit policy when the observed portal identity is complete.
    route, planned_from = configure_drop({{name = "alt", target_name = "in", target_map_id = 2,
        x = 740, y = 0, type = 2, script = ""}}, 4)
    for attempt = 1, 4 do
        world.character.x = 606
        status, reason, event = travel.step(route, ctx, world)
        assert(status == "running" and event.drop_attempt == attempt)
        prepare_next_drop(route, planned_from)
    end
    world.character.x = 606
    status, reason = travel.step(route, ctx, world)
    assert(status == "running" and not reason and route.alternate and route.alternate.portal == "alt"
        and route.edge_retries == 4 and commands[#commands] == "stop")

    -- A different actual platform keeps the existing failed-edge exclusion.
    route = configure_drop(nil)
    move.step = function(mover)
        mover.last_failure = {kind = "drop", from = 17, to = 20, phase = "wait", landing_platform = 21}
        return "failed", "landing_mismatch"
    end
    world.character.x = 700
    status, reason, event = travel.step(route, ctx, world)
    assert(status == "running" and event.blocked == "17:20:drop" and route.edge_retries == 1)

    -- An in-range landing on the expected platform remains the normal success path.
    route = configure_drop(nil)
    move.step = function(mover) mover.index = mover.index + 1; return "done" end
    world.character.x = 626
    status, reason, event = travel.step(route, ctx, world)
    assert(status == "running" and not route.edge_retries and not event,
        "a successful expected-platform drop must not consume recovery budget")
    terrain.portal_stands = prior_stands
    ctx.scene.terrain.portals = nil
end

-- Replay the historical 32->39 deep-downjump failure once. The second plan
-- starts from the actual confirmed platform and uses the real shallow alternative.
local actual_graph=assert(original_build(dofile("bot/test/fixtures/map_103010000.lua").navigation))
local actual_plan=original_plan
local replay_legacy_deep_downjump=true
terrain.build=function() return actual_graph end
terrain.platform_at=original_at
terrain.plan=function(g,from,to,options)
    if replay_legacy_deep_downjump and not next(options.blocked) then
        replay_legacy_deep_downjump=false
        return {{kind="downjump",from=32,to=39,x=450,destination=450,rise=810,
            provenance="derived_downjump"}}
    end
    if options.blocked["32:39"] then assert(from==32, "replan must use grounded platform") end
    return actual_plan(g,from,to,options)
end
ctx.scene.terrain.navigation={};ctx.tick.time=20
ctx.game.character={movement={max_speed=125,max_jump_height=77},physics={velocity={x=0,y=0}}}
world={ready=true,map_id=103010000,scene_generation=1,character={x=445,y=696,on_ground=true}}
retry_state=travel.new({{map=103010000,portal="east00",x=1530,y=1618}},104040000)
status,reason,event=travel.step(retry_state,ctx,world)
assert(status=="running" and retry_state.mover.edges[1].from==32 and retry_state.mover.edges[1].to==39)
move.step=function(mover)
    mover.last_failure={kind="downjump",from=32,to=39,phase="wait",velocity_x=0,velocity_y=0}
    return "failed","downjump_unavailable"
end
status,reason,event=travel.step(retry_state,ctx,world)
assert(status=="running" and event.blocked=="32:39" and event.edge.phase=="wait")
status,reason,event=travel.step(retry_state,ctx,world)
local replanned=retry_state.mover.edges
assert(status=="running" and #replanned==3 and replanned[1].to==31 and replanned[2].to==5 and replanned[3].to==39)
-- If an ostensibly completed first edge lands on the wrong platform, abandon
-- the remaining chain and block that edge before re-evaluating the live floor.
move.step=function(mover)
    mover.last_failure=nil;mover.index=2
    world.character={x=445,y=696,on_ground=true}
    return "running"
end
status,reason,event=travel.step(retry_state,ctx,world)
assert(status=="running" and event.blocked=="32:31" and event.edge.phase=="edge_complete"
    and retry_state.path==nil, "wrong platform must abandon the stale path")
local replanned_from
terrain.plan=function(g,from,to,options)
    replanned_from=from
    assert(options.blocked["32:31"] and options.blocked["32:39"])
    return actual_plan(g,from,to,options)
end
status=travel.step(retry_state,ctx,world)
assert(replanned_from==32, "deviation must replan from the actual grounded platform")
-- Intermediate rope nodes are not grounded platform landings.
retry_state=travel.new({{map=103010000,portal="east00",x=1530,y=1618}},104040000)
retry_state.graph,retry_state.generation=actual_graph,1
retry_state.path=true;retry_state.mover={index=1,edges={{kind="rope_climb",from=51,to=52,rope_index=1}}}
world.character={x=445,y=696,on_ground=false}
move.step=function(mover) mover.index=2;return "running" end
status,reason=travel.step(retry_state,ctx,world)
assert(status=="running" and retry_state.path and not retry_state.edge_retries,
    "intermediate rope nodes must not be checked as platform landings")
-- Real 103020000 portal travel must now plan the evidenced P3->P5 bridge.
local forest_fixture=dofile("bot/test/fixtures/map_103020000.lua")
local forest_graph=assert(original_build(forest_fixture.navigation))
terrain.build=function() return forest_graph end
terrain.platform_at,terrain.plan=original_at,original_plan
move.new,move.set_path,move.step=original_new,original_set,original_step
ctx.scene.terrain.navigation=forest_fixture.navigation
ctx.game.character={movement={max_speed=125,max_jump_height=77.00625},physics={velocity={x=0,y=0}}}
world={ready=true,map_id=103020000,scene_generation=1,character={x=2412,y=575,on_ground=true}}
local forest_state=travel.new({{map=103020000,portal="east00",x=4618,y=334}},103030000)
status,reason,event=travel.step(forest_state,ctx,world)
assert(status=="running" and event.kind=="plan" and #forest_state.mover.edges==23
    and forest_state.mover.edges[1].from==3
    and forest_state.mover.edges[6].kind=="rope_climb"
    and forest_state.mover.edges[6].from==51 and forest_state.mover.edges[6].to==50
    and forest_state.mover.edges[8].kind=="rope_grab"
    and forest_state.mover.edges[8].from==8 and forest_state.mover.edges[8].rope_index==1
    and forest_state.mover.edges[#forest_state.mover.edges].to==5)
local travel_bridge
for _,edge in ipairs(forest_state.mover.edges) do
    if edge.from==1 and edge.to==4 then travel_bridge=edge;break end
end
assert(travel_bridge and travel_bridge.kind=="horizontal_jump"
    and travel_bridge.provenance=="native_drop_promoted",
    "portal travel must carry the real planner's evidenced directional bridge")
move.step=function(mover)
    mover.index=#mover.edges+1
    world.character.x,world.character.y,world.character.on_ground=4618,335,true
    return "done"
end
ctx.tick.time=20
assert(travel.step(forest_state,ctx,world)=="running" and forest_state.path==nil)
ctx.tick.time=20.1
assert(travel.step(forest_state,ctx,world)=="running" and forest_state.portal_wait==20.1
    and commands[#commands]=="up",
    "completed production movement must activate east00 from captured platform 5")
terrain.build=function() return graph end
terrain.platform_at=function(_,x) return x<50 and 1 or 2 end
world={ready=true,map_id=1,scene_generation=1,character={x=0,y=0,on_ground=true}}
ctx.tick.time=1.7
-- A blocked failed edge with no alternative stops instead of reusing it.
move.step=function(mover)
    mover.last_failure={kind=mover.edges[mover.index].kind,from=1,to=2}
    return "failed","no_progress"
end
retry_plans=0
terrain.plan=function(_,_,_,options)
    retry_plans=retry_plans+1
    if retry_plans==1 then return {{kind="drop",from=1,to=2}} end
    assert(options.blocked["1:2:drop"]);return nil,"no_path"
end
retry_state=travel.new({{map=1,portal="out",x=100,y=0}},2)
world.character={x=0,y=0,on_ground=true};ctx.tick.time=1.7
travel.step(retry_state,ctx,world);travel.step(retry_state,ctx,world)
status,reason=travel.step(retry_state,ctx,world)
assert(status=="failed" and reason=="no_path" and retry_plans==2 and commands[#commands]=="stop")
-- An exhausted, unsubmitted horizontal runup waits for a unique stable landing;
-- the real 106010100 incident landed at x=1687 on source, not target [1716,1884].
do
    local prior_plan,prior_at,prior_step=terrain.plan,terrain.platform_at,move.step
    local run_plans,run_steps=0,0
    terrain.platform_at=function(_,x,_,_,details)
        local index=x>=1716 and 12 or 13
        local match={index=index,ambiguous=false,candidates={{index=index,distance=0}}}
        return details and index or index,details and match or nil
    end
    terrain.plan=function() run_plans=run_plans+1;return {{kind="horizontal_jump",from=13,to=12}} end
    move.step=function(mover)
        run_steps=run_steps+1
        mover.last_failure={kind="horizontal_jump",from=13,to=12,phase="directional_runup",
            detail="runup_airborne",launch_source=nil,jump_submitted=false}
        return "failed","runup_unavailable"
    end
    local function exhaust_at(t)
        local route=travel.new({{map=106010100,portal="dun00",x=3109,y=128}},105040000)
        route.graph={model={stand_height=20},platforms={[13]={left=1536,right=1704},[12]={left=1716,right=1884}}}
        route.mover={edges={{kind="horizontal_jump",from=13,to=12,x=1696,destination=1724}},index=1}
        route.path=route.mover.edges;route.generation=7;route.edge_retries=4
        world={ready=true,map_id=106010100,scene_generation=7,character={x=1606,y=-482,on_ground=false}}
        ctx.tick.time=t
        assert(travel.step(route,ctx,world)=="running" and route.edge_recovery.terminal and held.x==nil,
            "exhaustion should release and observe rather than fail on an airborne frame")
        return route
    end
    local exhausted=exhaust_at(40)
    world.character={x=1687,y=-475,on_ground=true};ctx.tick.time=40.1
    assert(travel.step(exhausted,ctx,world)=="running" and run_plans==0)
    ctx.tick.time=40.5;status,reason=travel.step(exhausted,ctx,world)
    assert(status=="failed" and reason=="runup_interrupted_landed_source" and run_plans==0
        and run_steps==1 and held.x==nil and not held.jump,
        "stable source landing must fail safely without resubmitting the jump")

    local interrupted=exhaust_at(50)
    ctx.tick.time=50.1
    assert(travel.step(interrupted,ctx,world)=="running" and not interrupted.edge_recovery.stable_since)
    travel.suspend(interrupted,ctx,true)
    world.character={x=1687,y=-475,on_ground=true};ctx.tick.time=52.1
    assert(travel.step(interrupted,ctx,world)=="running", "suspended airborne observations cannot establish stability")
    ctx.tick.time=52.2;world.character.on_ground=false
    assert(travel.step(interrupted,ctx,world)=="running")
    ctx.tick.time=52.3;world.character.on_ground=true
    assert(travel.step(interrupted,ctx,world)=="running")
    ctx.tick.time=52.5
    assert(travel.step(interrupted,ctx,world)=="running", "a later airborne update restarts ground stability")
    ctx.tick.time=52.7;status,reason=travel.step(interrupted,ctx,world)
    assert(status=="failed" and reason=="runup_interrupted_landed_source" and run_steps==2 and run_plans==0)

    local deadline=exhaust_at(60)
    ctx.tick.time=61;world.character={x=1724,y=-475,on_ground=true}
    status,reason=travel.step(deadline,ctx,world)
    assert(status=="failed" and reason=="runup_landing_unconfirmed" and run_steps==3 and run_plans==0)

    local wrong_scene=exhaust_at(70)
    ctx.tick.time=70.2;world.scene_generation=8
    status,reason=travel.step(wrong_scene,ctx,world)
    assert(status=="failed" and reason=="runup_landing_identity_changed" and run_steps==4 and run_plans==0)
    terrain.plan,terrain.platform_at,move.step=prior_plan,prior_at,prior_step
    world={ready=true,map_id=1,scene_generation=1,character={x=0,y=0,on_ground=true}}
    ctx.tick.time=4
end
-- A suspended airborne retry must stop after the bounded observation window.
retry_state=travel.new({{map=1,portal="out",x=100,y=0}},2)
retry_state.graph, retry_state.mover, retry_state.generation = graph,{},1
retry_state.started,retry_state.edge_retry_wait=2,2
world.character.on_ground=false;ctx.tick.time=5.1
status,reason=travel.step(retry_state,ctx,world)
assert(status=="running" and commands[#commands]=="stop")
ctx.tick.time=12.1
status,reason=travel.step(retry_state,ctx,world)
assert(status=="failed" and reason=="airborne_unrecoverable" and commands[#commands]=="stop")
-- Fixture position (146,878) is on rope 12 and 2px from P31, not grounded.
local actual_graph=assert(original_build(dofile("bot/test/fixtures/map_103010000.lua").navigation))
terrain.platform_at=original_at
ctx.game.character.physics={velocity={x=0,y=0}}
world={ready=true,map_id=103010000,scene_generation=1,character={x=146,y=878,on_ground=false}}
local function recovery_state()
    return {legs={{map=103010000,portal="east00",x=1530,y=1618}},goal=104040000,index=1,
        graph=actual_graph,generation=1,mover={},edge_retry_wait=20,started=20,
        blocked={["31:5"]=true},edge_retries=1,
        edge_recovery={phase="observe",x=146,y=878,stable_since=20,expected=5}}
end
local function rec_tick(s,time,y,ground)
    ctx.tick.time=time;world.character.y=y;world.character.on_ground=ground
    return travel.step(s,ctx,world)
end
assert(original_at(actual_graph,146,878,20)==31)
local recovery=recovery_state();local before_plans=plans
assert(rec_tick(recovery,20.3,878,false)=="running" and not recovery.edge_recovery.on_rope)
assert(rec_tick(recovery,20.7,878,false)=="running" and commands[#commands]=="down")
assert(rec_tick(recovery,20.73,881,false)=="running")
assert(rec_tick(recovery,20.76,884,false)=="running" and recovery.edge_recovery.on_rope)
assert(plans==before_plans, "platform proximity alone never triggers planning")
local grounded_from
terrain.plan=function(_,from,_,options)
    grounded_from=from;assert(options.blocked["31:5"]);return nil,"no_path"
end
status,reason=rec_tick(recovery,21,876,true)
assert(status=="failed" and reason=="no_path" and grounded_from==31,
    "grounded recovery replans from observed platform with original block")
recovery=recovery_state()
rec_tick(recovery,20.7,878,false)
rec_tick(recovery,22,878,false)
assert(commands[#commands]=="up")
rec_tick(recovery,22.4,878,false)
assert(commands[#commands]=="jump" and held.y=="up" and held.jump, "rope recovery must hold up and jump")
status,reason=rec_tick(recovery,22.5,876,true)
assert(not held.jump and held.x==nil and held.y==nil, "grounded recovery releases jump and both axes")
assert(status=="failed" and grounded_from==31, "jump recovery waits for real ground")
recovery=recovery_state();rec_tick(recovery,20.7,878,false);rec_tick(recovery,22,878,false)
rec_tick(recovery,22.4,878,false);rec_tick(recovery,22.8,878,false)
status,reason=rec_tick(recovery,30.1,878,false)
assert(status=="failed" and reason=="airborne_unrecoverable" and commands[#commands]=="stop")
local report=captured_events[#captured_events]
assert(report.kind=="travel/airborne_recovery" and report.data.actual_platform==31
    and report.data.expected_platform==5 and report.data.on_ground==false
    and report.data.velocity_x==0 and report.data.velocity_y==0,
    "terminal event preserves observed/expected platform and physics")
-- A fast fall is not climbing, even when the actor happens to be near a rope.
recovery=recovery_state();rec_tick(recovery,20.7,878,false)
rec_tick(recovery,20.73,888,false);rec_tick(recovery,20.76,898,false)
assert(not recovery.edge_recovery.on_rope, "free fall must not establish rope attachment")
terrain.platform_at=function(_,x) return x<50 and 1 or 2 end
terrain.plan=function(_,_,_,options) plans=plans+1;return {{from=1,to=2}} end
world={ready=true,map_id=1,scene_generation=1,character={x=0,y=0,on_ground=true}}
ctx.tick.time=0
local alignment = travel.new({{map=1,portal="out",x=30,y=0}}, 2)
held.y="up"; held.jump=true
assert(travel.step(alignment, ctx, world) == "running"
    and commands[#commands-1] == "stop" and commands[#commands] == "right"
    and held.x == "right" and held.y == nil and held.jump == false,
    "horizontal portal alignment must release stale vertical and action intents")
state = {legs = {{map = 1, portal = "out", x = 0, y = 0}}, goal = 2}
assert(travel.step(state, ctx, world) == "running" and state.portal_wait == 0 and commands[#commands] == "up"
    and held.x == nil and held.y == "up", "portal up must clear horizontal axis")
ctx.tick.time = 0.3
travel.step(state, ctx, world)
assert(commands[#commands] == "stop" and state.index == 1)
world.map_id = 2
status, reason, event = travel.step(state, ctx, world)
assert(status == "running" and event.kind == "portal/confirmed" and state.index == 2)
status, reason, event = travel.step(state, ctx, world)
assert(status == "done" and event.kind == "done")
state = {legs = {{map = 1, portal = "out", x = 0, y = 0}}, goal = 2}
status, reason = travel.step(state, ctx, world)
assert(status == "failed" and reason == "unexpected_map")
world.ready = false
status, reason = travel.step(state, ctx, world)
assert(status == "failed" and reason == "world_unavailable")
world.ready, world.map_id = true, 1
ctx.tick.time = 10
state = travel.new({{map = 1, portal = "out", x = 0, y = 0}}, 2)
travel.step(state, ctx, world)
ctx.tick.time = 13.1
status, reason, event = travel.step(state, ctx, world)
assert(status == "failed" and reason == "portal_timeout" and commands[#commands] == "stop",
    "an unconfirmed portal must stop without a second attempt")
travel.stop(state, ctx)
assert(commands[#commands] == "stop")

local policy_state = {legs={{map=1,portal="out",x=100,y=0}},goal=2}
world.ready,world.map_id = true,1
terrain.plan = function(_,_,_,options)
    assert(options.drop_policy == "conservative")
    options.drop_rejections.count=1
    options.drop_rejections.first={kind="drop",from=1,to=2,x=1,destination=100,rise=30}
    return nil,"no_path"
end
status, reason = travel.step(policy_state,ctx,world)
assert(status=="failed" and reason=="no_path:drop_rejected_unproven" and commands[#commands]=="stop")
assert(captured_events[#captured_events].kind=="drop_rejected_unproven"
    and captured_events[#captured_events].data.first.from==1, "rejected drop event identifies an example")
terrain.build, terrain.platform_at, terrain.plan = original_build, original_at, original_plan
move.new, move.set_path, move.step = original_new, original_set, original_step

-- Directed itinerary 1 -> 2 -> 3. The original exit and another door to 2
-- stand on a separate island. The only usable alternative rejoins at 3.
local function door(name, x, y, to)
    return {name=name,x=x,y=y,type=2,target_map_id=to,target_name="in00"}
end
local doors = {
    door("original", 1050, 0, 2), door("alternative", 1010, 0, 2), door("direct", 70, 0, 3),
    door("backtrack", 1, 0, 1), door("off_itinerary", 2, 0, 4), door("script", 3, 0, 3),
    door("duplicate", 4, 0, 3), door("duplicate", 5, 0, 3), door("malformed", 6, 0, 3),
    door("special", 7, 0, 3), door("overlap_a", 8, 0, 3), door("overlap_b", 8, 0, 3),
    door("too_high", 40, -69, 2), door("conflict", 10, 0, 2),
}
doors[6].script, doors[9].malformed, doors[10].type = "custom", true, 10
local isolated = {model={stand_height=70,wall_margin=12,min_platform_width=16,jump_rise=75,
    drop_min=4,drop_max=65,rope_grab=76},terrain_left=0,terrain_right=1100,walls={},ropes={},platforms={
        {index=1,left=0,right=80,open_left=true,open_right=true,segments={0,80,0,0}},
        {index=2,left=1000,right=1100,open_left=true,open_right=true,segments={1000,1100,0,0}}},
    candidates={walk={},step={},jumpup={},drop={},rope={}}}
ctx.scene.terrain={status="available",navigation=isolated,portals=doors}
ctx.tick.time=0
world={ready=true,map_id=1,scene_generation=1,character={x=40,y=0,on_ground=false}}
local itinerary={{map=1,portal="original",x=1050,y=0},{map=2,portal="exit",x=0,y=0}}
state=travel.new(itinerary,3)
assert(travel.step(state,ctx,world)=="running" and not state.alternatives and not state.path
    and commands[#commands]=="stop", "the projection of an airborne actor is not a valid starting platform")
world.character.on_ground=true
assert(travel.step(state,ctx,world)=="running" and state.alternate.portal=="alternative"
    and #state.alternatives==4 and commands[#commands]=="stop")
assert(travel.step(state,ctx,world)=="running" and state.alternate.portal=="conflict"
    and state.index==1 and commands[#commands]=="stop", "an alternative itself must pass local preflight")
world.character.x=10
assert(travel.step(state,ctx,world)=="running" and state.alternate.portal=="too_high"
    and commands[#commands]=="stop" and captured_events[#captured_events].data.reason=="portal_activation_ambiguous")
assert(travel.step(state,ctx,world)=="running" and state.alternate.portal=="direct"
    and commands[#commands]=="stop", "a floor below the portal window cannot activate the door")
local switched=captured_events[#captured_events]
assert(switched.kind=="travel/exit_alternate" and switched.data.rejected=="too_high"
    and switched.data.portal=="direct" and switched.data.to==3 and switched.data.reason=="exit_platform_unavailable")
world.character.x=70
assert(travel.step(state,ctx,world)=="running" and commands[#commands]=="up" and state.portal_wait==0)
world.map_id=3
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and event.portal=="direct" and state.index==3 and not state.alternate)
assert(travel.step(state,ctx,world)=="done")

-- A dispatched original door is an uncertain transaction until the scene
-- matches its target; even an immediately reachable alternate is not attempted.
world.map_id,world.character.x=1,1050
ctx.tick.time=119
state=travel.new(itinerary,3); state.started=0
assert(travel.step(state,ctx,world)=="running" and commands[#commands]=="up")
ctx.tick.time=122.1
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="portal_timeout" and not state.alternate and commands[#commands]=="stop")

-- A suspension releases input without forgetting the generation of a
-- pending portal. Re-entering the same map is not a confirmed transition.
state=travel.new(itinerary,3)
assert(travel.step(state,ctx,world)=="running" and state.portal_wait)
travel.suspend(state,ctx)
world.scene_generation=2
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="portal_result_unconfirmed" and commands[#commands]=="stop")

-- The closest floor to the portal is below its window; a legal upper
-- floor at the same X must still be used, without moving to the lower one.
local stacked = {model=isolated.model,terrain_left=0,terrain_right=80,walls={},ropes={},
    platforms={{index=1,left=0,right=80,open_left=false,open_right=false,segments={0,80,-30,-30}},
        {index=2,left=0,right=80,open_left=false,open_right=false,segments={0,80,26,26}}},
    candidates=isolated.candidates}
ctx.scene.terrain={status="available",navigation=stacked}
world={ready=true,map_id=1,scene_generation=1,character={x=40,y=-30,on_ground=true}}
state=travel.new({{map=1,portal="upper",x=40,y=0}},2)
ctx.tick.time=0
ctx.game.character.physics.velocity.x=125
assert(travel.step(state,ctx,world)=="running" and not state.portal_wait and commands[#commands]=="stop")
world.character.x=50
ctx.tick.time=0.1
ctx.game.character.physics.velocity.x=4
assert(travel.step(state,ctx,world)=="running" and not state.portal_wait and commands[#commands]=="stop")
ctx.tick.time=0.16
ctx.game.character.physics.velocity.x=0
assert(travel.step(state,ctx,world)=="running" and state.portal_wait==0.16 and commands[#commands]=="up",
    "ordinary portal waits for braking and accepts legal drift within its window")

-- The full native window can overlap solid floor even though the door's
-- centre line is outside the platform or farther than stand_height.
for _, sample in ipairs({{1050,80,1050},{85,0,79}}) do
    local x, y, actor_x = table.unpack(sample)
    ctx.scene.terrain={status="available",navigation=isolated,portals={door("out",x,y,2)}}
    world.character={x=actor_x,y=0,on_ground=true}
    state=travel.new({{map=1,portal="out",x=x,y=y}},2)
    assert(travel.step(state,ctx,world)=="running" and state.portal_wait and commands[#commands]=="up",
        "any supported position inside the activation window is a valid approach")
end

-- An original route does not authorize selecting whichever overlapping door
-- the client happens to use, even if a duplicate shares the intended name.
ctx.scene.terrain={status="available",navigation=isolated,
    portals={door("out",40,0,2),door("out",43,0,9)}}
world.character={x=40,y=0,on_ground=true}
state=travel.new({{map=1,portal="out",x=40,y=0}},2)
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="portal_activation_ambiguous" and not state.portal_wait and held.y==nil)

ctx.scene.terrain={status="available"}
-- Use real graph planning with a synthetic rope, and simulate only the mover's
-- confirmed attachment/position so we can test travel's portal lifecycle.
local fixture = dofile("bot/test/fixtures/rope_terrain.lua")
local rope_graph = assert(terrain.build(fixture.navigation))
local path = assert(terrain.plan(rope_graph, 1, nil, {speed=125, max_jump_height=77,
    rope_target={index=1,y=-120}}))
assert(path[#path].kind == "rope_climb" and path[#path].rope_portal and path[#path].target_y == -120)
assert(path[1].kind == "rope_grab", "plan must establish rope attachment")
local multi_path, multi_reason, multi_rope = terrain.plan(rope_graph, 1, nil, {speed=125, max_jump_height=77,
    rope_targets={{index=1,y=-120},{index=1,y=-80}}})
assert(multi_path and multi_reason == nil and multi_rope == 1 and multi_path[#multi_path].rope_portal,
    "multi-target rope planning must stop at one reachable verified rope target")
local down_path = assert(terrain.plan(rope_graph, 2, nil, {speed=125, max_jump_height=77,
    drop_policy="conservative", rope_target={index=1,y=-120}}))
assert(down_path[#down_path].kind=="rope_climb" and down_path[#down_path].rise>0,
    "descending-preference search must fall back to the rope when needed")
assert(not terrain.platform_at(rope_graph,330,-120,70), "portal is not on a platform")
-- Only the rope and portal coordinates are sourced from 104040000; the
-- platform below is synthetic, not a claim about the full live map.
local portal_geometry = {model=fixture.navigation.model,terrain_left=800,terrain_right=1100,
    platforms={{index=1,left=850,right=1000,open_left=true,open_right=true,segments={850,1000,-668,-668}}},
    walls={},ropes={{index=8,x=958,y1=-1103,y2=-668,platforms={}}},
    candidates={walk={},step={},jumpup={},drop={},rope={}}}
local portal_graph = assert(terrain.build(portal_geometry))
assert(not terrain.platform_at(portal_graph,958,-851,70))
local portal_path = assert(terrain.plan(portal_graph,1,nil,{speed=125,max_jump_height=77,
    rope_target={index=8,y=-851}}))
assert(portal_path[1].kind=="rope_grab" and portal_path[#portal_path].kind=="rope_climb"
    and portal_path[#portal_path].target_y==-851 and portal_path[#portal_path].rope_index==8)
local original_nodes = #portal_graph.rope_nodes
local same_height_path = assert(terrain.plan(portal_graph,1,nil,{speed=125,max_jump_height=77,
    rope_target={index=8,y=-863}}))
assert(same_height_path[#same_height_path].target_y == -863 and #portal_graph.rope_nodes == original_nodes,
    "target at an existing sample height must not mutate the shared graph")
local bad, bad_reason = terrain.plan(portal_graph,1,nil,{rope_target={index=8,y=-1200}})
assert(not bad and bad_reason=="rope_target_invalid")
ctx.scene.terrain.navigation = fixture.navigation
ctx.game.character.movement = {max_speed=125,max_jump_height=77}
ctx.tick.time = 0
world = {ready=true,map_id=fixture.map_id,scene_generation=1,character={x=260,y=0,on_ground=true}}
state = travel.new({{map=fixture.map_id,portal="in00",x=330,y=-120}}, fixture.map_id+1)
status, reason, event = travel.step(state,ctx,world)
assert(status=="running" and event.kind=="plan" and state.rope_portal.index==1)
assert(state.mover.edges[#state.mover.edges].rope_portal)
move.step = function(mover)
    mover.on_rope, mover.rope_index = true, 1
    mover.index = #mover.edges
    world.character.x,world.character.y,world.character.on_ground=330,-120,false
    return "done"
end
ctx.tick.time=1
status,reason=travel.step(state,ctx,world)
assert(status=="running" and state.portal_wait==1 and commands[#commands]=="up")
ctx.tick.time=1.3; travel.step(state,ctx,world)
assert(commands[#commands]=="stop", "portal activation releases input while waiting")
world.map_id=fixture.map_id+1
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and event.kind=="portal/confirmed" and state.index==2)
assert(travel.step(state,ctx,world)=="done")

-- The portal may fire as an already-confirmed rope climb crosses the door.
world.map_id=fixture.map_id;world.character={x=260,y=0,on_ground=true};ctx.tick.time=2
state=travel.new({{map=fixture.map_id,portal="in00",x=330,y=-120}},fixture.map_id+1)
travel.step(state,ctx,world)
state.mover.index=#state.mover.edges;state.mover.on_rope=true;state.mover.rope_index=1
world.character={x=330,y=-90,on_ground=false}
move.step=function() return "running" end
travel.step(state,ctx,world)
assert(state.rope_portal_armed and not state.portal_wait)
world.map_id=fixture.map_id+1
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and event.kind=="portal/confirmed")

-- A real mover detects that its rope-grab source was lost in midair.
-- Travel must release input and wait for a real landing before replanning.
world.map_id=fixture.map_id;world.character={x=260,y=0,on_ground=true};ctx.tick.time=10
state=travel.new({{map=fixture.map_id,portal="in00",x=330,y=-120}},fixture.map_id+1)
move.step=original_step
assert(travel.step(state,ctx,world)=="running")
local old_edge=state.mover.edges[state.mover.index]
assert(old_edge.kind=="rope_grab")
assert(travel.step(state,ctx,world)=="running")
world.character={x=330,y=100,on_ground=false};ctx.tick.time=10.1
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and event.kind=="edge/retry" and state.edge_retry_wait==10.1
    and not event.blocked and commands[#commands]=="stop")
local planned_from
terrain.plan=function(_,from,_,options)
    planned_from=from
    assert(next(options.blocked)==nil, "interruptions before a grab must not block the edge")
    return {{kind="rope_grab",from=from,to=old_edge.to,x=330,destination=330,rope_index=1}}
end
ctx.tick.time=11
-- Matching a platform's height in midair does not confirm a landing.
world.character={x=330,y=200,on_ground=false}
assert(travel.step(state,ctx,world)=="running" and not planned_from and commands[#commands]=="stop")
world.character.on_ground=true;ctx.tick.time=11.1
terrain.platform_at=function(g,x,y,tolerance,details)
    if x==330 and y==200 and details then
        return 3, {candidates={{index=3,distance=0}, {index=2,distance=0}}}
    end
    return original_at(g,x,y,tolerance,details)
end
assert(travel.step(state,ctx,world)=="running" and not planned_from and commands[#commands]=="stop",
    "a grounded but ambiguous projection does not establish a source platform")
terrain.platform_at=original_at;ctx.tick.time=11.2
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and event.kind=="plan" and planned_from==3 and not state.edge_retry_wait,
    "replan must start at the actual landed platform without blocking the unattempted edge")
state.edge_retries=4
move.step=function() return "failed","rope_source_mismatch" end
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="rope_source_mismatch" and commands[#commands]=="stop")
terrain.plan=original_plan

-- A possibly triggered rope portal cannot restart its path after a failure.
state=travel.new({{map=fixture.map_id,portal="in00",x=330,y=-120}},fixture.map_id+1)
world.character={x=260,y=0,on_ground=true}
assert(travel.step(state,ctx,world)=="running" and state.path)
state.rope_portal_armed=true
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="rope_source_mismatch" and not state.edge_retry_wait
    and commands[#commands]=="stop", "no movement recovery after possible portal activation")

-- Mocked mover: no platform (even while reporting grounded) must wait at most
-- three seconds without issuing another mover step or replanning.
world.character={x=260,y=0,on_ground=true};ctx.tick.time=20
state=travel.new({{map=fixture.map_id,portal="in00",x=330,y=-120}},fixture.map_id+1)
assert(travel.step(state,ctx,world)=="running")
local mismatch_steps=0
move.step=function() mismatch_steps=mismatch_steps+1;return "failed","rope_source_mismatch" end
world.character={x=700,y=500,on_ground=false}
assert(travel.step(state,ctx,world)=="running" and state.edge_retry_wait==20)
world.character.on_ground=true;ctx.tick.time=22.99
assert(travel.step(state,ctx,world)=="running" and mismatch_steps==1 and commands[#commands]=="stop")
ctx.tick.time=23
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="rope_replan_not_grounded" and mismatch_steps==1
    and commands[#commands]=="stop")

-- Unreachable rope, failed climb, uncertain attachment, and timeout fail closed.
world.map_id=fixture.map_id;world.character={x=260,y=0,on_ground=true};ctx.tick.time=3
state=travel.new({{map=fixture.map_id,portal="in00",x=330,y=-120}},fixture.map_id+1)
terrain.plan=function() return nil,"no_path" end
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="rope_portal_no_path" and commands[#commands]=="stop")
terrain.plan=original_plan
state=travel.new({{map=fixture.map_id,portal="in00",x=330,y=-120}},fixture.map_id+1)
travel.step(state,ctx,world)
move.step=function() return "failed","rope_mismatch" end
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="rope_mismatch" and commands[#commands]=="stop" and not state.retries)
state=travel.new({{map=fixture.map_id,portal="in00",x=330,y=-120}},fixture.map_id+1)
travel.step(state,ctx,world)
move.step=function(mover) mover.on_rope=false;return "done" end
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="rope_portal_position_unconfirmed" and commands[#commands]=="stop")
state=travel.new({{map=fixture.map_id,portal="in00",x=330,y=-120}},fixture.map_id+1)
travel.step(state,ctx,world)
move.step=function(mover) mover.on_rope=true;mover.rope_index=1;world.character.x,world.character.y,world.character.on_ground=330,-120,false;return "done" end
travel.step(state,ctx,world);ctx.tick.time=6.1
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="rope_portal_timeout" and commands[#commands]=="stop")

-- Production 104040000 geometry plans from the captured spawn through rope7
-- and finishes on rope8 at the in00 portal; this is not a synthetic platform claim.
move.new,move.set_path,move.step=original_new,original_set,original_step
terrain.build,terrain.platform_at,terrain.plan=original_build,original_at,original_plan
local training_navigation=dofile("bot/test/fixtures/map_104040000.lua")
ctx.scene.terrain={status="available",navigation=training_navigation}
ctx.game.character={movement={max_speed=125,max_jump_height=77.00625},physics={velocity={x=0,y=0}}}
world={ready=true,map_id=104040000,scene_generation=1,character={x=1247,y=150,on_ground=true}}
state=travel.new({{map=104040000,portal="in00",x=958,y=-851}},104040001)
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and event.kind=="plan" and state.rope_portal.index==8
    and #state.mover.edges==26 and state.mover.edges[7].from==6
    and state.mover.edges[14].from==12 and state.mover.edges[#state.mover.edges].rope_portal,
    "captured training-map travel must retain an executable rope8 portal plan")
state.mover.index=#state.mover.edges
move.step=function(mover)
    mover.on_rope,mover.rope_index=true,8
    mover.index=#mover.edges+1
    world.character.x,world.character.y,world.character.on_ground=958,-851,false
    return "done"
end
ctx.tick.time=7
assert(travel.step(state,ctx,world)=="running" and state.portal_wait==7 and commands[#commands]=="up")
world.map_id=104040001
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and event.kind=="portal/confirmed")

-- Drive the real mover through the captured P25->P27 wrong-platform landing so
-- travel/edge_failed is verified against production failure metadata, not only mocks.
move.new, move.set_path, move.step = original_new, original_set, original_step
terrain.build, terrain.platform_at, terrain.plan = original_build, original_at, original_plan
captured_events={}
local town_fixture=dofile("bot/test/fixtures/map_100040000.lua")
ctx.scene.terrain={status="available",navigation=town_fixture.navigation}
ctx.game.character={movement={max_speed=125,max_jump_height=77.00625},physics={velocity={x=0,y=0}}}
world={ready=true,map_id=town_fixture.map_id,scene_generation=1,
    character={x=182,y=893.61538461538,on_ground=true}}
state=travel.new({{map=town_fixture.map_id,portal="diagnostic",x=105,y=885.76595744681}},100040001)
ctx.tick.time=30
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and event.kind=="plan" and #state.mover.edges==1
    and state.mover.edges[1].kind=="horizontal_jump")
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and reason==nil and state.mover.phase=="directional_approach")
world.character.y, world.character.on_ground = 890.61538461538, false
ctx.tick.time = 30.03
assert(travel.step(state,ctx,world)=="running" and state.mover.phase=="directional_approach"
    and held.x==nil and not held.jump, "a horizontal jump approach waits over its source as well")
world.character.y, world.character.on_ground = 893.61538461538, true
world.character.x=state.mover.runup_target;ctx.tick.time=30.1
assert(travel.step(state,ctx,world)=="running" and state.mover.phase=="directional_settle")
ctx.tick.time=30.2
assert(travel.step(state,ctx,world)=="running" and state.mover.phase=="directional_runup")
world.character.x=state.mover.runup_launch_x+8
ctx.game.character.physics.velocity={x=-125,y=0};ctx.tick.time=30.3
assert(travel.step(state,ctx,world)=="running" and state.mover.phase=="flight")
world.character={x=130,y=850,on_ground=false}
ctx.game.character.physics.velocity={x=-100,y=-200};ctx.tick.time=30.4
assert(travel.step(state,ctx,world)=="running")
world.character={x=85,y=1037,on_ground=true}
ctx.game.character.physics.velocity={x=0,y=0};ctx.tick.time=30.8
status,reason,event=travel.step(state,ctx,world)
local real_failure=captured_events[#captured_events]
assert(status=="running" and event.kind=="edge/retry" and real_failure.kind=="travel/edge_failed")
assert(real_failure.data.edge_kind=="horizontal_jump"
    and real_failure.data.edge_provenance=="derived_horizontal"
    and real_failure.data.expected_platform==27 and real_failure.data.actual_platform==15
    and real_failure.data.source_left==174 and real_failure.data.target_right==113
    and real_failure.data.launch_x==190 and real_failure.data.launch_y==893.61538461538
    and real_failure.data.launch_source=="jump_command"
    and real_failure.data.launch_direction=="left"
    and real_failure.data.launch_contract_source=="planner"
    and real_failure.data.runup_target==282 and real_failure.data.runup_launch_x==182
    and real_failure.data.runup_distance==100 and real_failure.data.runup_available_distance==294
    and real_failure.data.landing_x==85 and real_failure.data.landing_platform==15,
    "real mover failures must retain structured planner, launch, and landing provenance")

-- Retreats may resume from a unique later leg, but reject routes whose saved
-- order cannot establish one unambiguous next map.
local retreat_legs = {
    {map=1,portal="first",x=10,y=0},
    {map=2,portal="middle",x=20,y=0},
    {map=3,portal="last",x=30,y=0},
}
local first_retreat = assert(travel.retreat_start(retreat_legs,4,1,4))
local middle_retreat = assert(travel.retreat_start(retreat_legs,4,2,4))
assert(first_retreat.retreat==true and first_retreat.index==1 and middle_retreat.index==2,
    "retreat state must preserve the saved leg order from either the first or a later unique source")
local rejected, reject_reason = travel.retreat_start(retreat_legs,4,9,4)
assert(not rejected and reject_reason=="current_map_unavailable")
rejected, reject_reason = travel.retreat_start({retreat_legs[1],retreat_legs[2],retreat_legs[1]},4,1,4)
assert(not rejected and reject_reason=="route_ambiguous")
rejected, reject_reason = travel.retreat_start({{map=4,portal="loop",x=0,y=0}},4,4,4)
assert(not rejected and reject_reason=="route_self_loop",
    "a route leg must never depart from its own final goal")
rejected, reject_reason = travel.retreat_start(retreat_legs,4,1,5)
assert(not rejected and reject_reason=="goal_mismatch")

-- Strict retreat-route loading keeps the established compact parser, while
-- rejecting obvious file corruption that its ordinary callers historically tolerate.
local original_open, route_text = io.open
io.open = function()
    return {read=function() return route_text end, close=function() end}
end
route_text = '{"from":1,"goal":4,"legs":[{"map":1,"portal":"first","x":10,"y":0}]}'
local loaded_legs, loaded_goal = travel.load_route("ignored",true)
assert(loaded_legs and loaded_goal==4 and loaded_legs[1].portal=="first")
route_text = route_text .. " trailing-corruption"
assert(not travel.load_route("ignored",true), "strict route loading must reject trailing non-JSON text")
route_text = '{"from":1,"goal":4,"goal":5,"legs":[{"map":1,"portal":"first","x":10,"y":0}]}'
assert(not travel.load_route("ignored",true), "strict route loading must reject duplicate envelope keys")
io.open = original_open

-- A retreat revalidates the live source portal before any directional input.
-- The static route name alone is never enough to activate a similar, scripted,
-- malformed, duplicated, displaced, or wrong-target portal.
terrain.build = function() return graph end
terrain.platform_at = function() return 1 end
terrain.plan = function() error("portal validation must run before planning") end
move.new = function() return {} end
move.set_path = function() error("portal validation test must not need a path") end
move.step = function() error("portal validation test must not move") end
ctx.scene.terrain = {status="available",navigation={},portals={}}
ctx.tick.time = 40
world = {ready=true,map_id=2,scene_generation=8,character={x=20,y=0,on_ground=true}}
local valid_middle = {index=2,name="middle",x=20,y=0,type=1,target_map_id=3,target_name="spawn"}
local function retreat_attempt(portals, terrain_status)
    commands = {}
    ctx.scene.terrain.status = terrain_status or "available"
    ctx.scene.terrain.portals = portals
    local retreat = assert(travel.retreat_start(retreat_legs,4,2,4))
    return retreat, travel.step(retreat,ctx,world)
end
local function issued_direction()
    for _, command in ipairs(commands) do
        if command=="up" or command=="down" or command=="left" or command=="right" or command=="jump" then
            return true
        end
    end
    return false
end
local retreat_state
retreat_state,status,reason = retreat_attempt(nil)
assert(status=="failed" and reason=="retreat_portal_unavailable" and not issued_direction(),
    "missing live portal observation must fail without directional input")
retreat_state,status,reason = retreat_attempt({{index=2,name="middle0",x=20,y=0,type=1,target_map_id=3}})
assert(status=="failed" and reason=="retreat_portal_missing" and not issued_direction())
retreat_state,status,reason = retreat_attempt({valid_middle,valid_middle})
assert(status=="failed" and reason=="retreat_portal_ambiguous" and not issued_direction())
retreat_state,status,reason = retreat_attempt({{index=2,name="middle",x=20,y=0,type=1,target_map_id=4}})
assert(status=="failed" and reason=="retreat_portal_mismatch" and not issued_direction())
retreat_state,status,reason = retreat_attempt({{index=2,name="middle",x=21,y=0,type=1,target_map_id=3}})
assert(status=="failed" and reason=="retreat_portal_mismatch" and not issued_direction())
retreat_state,status,reason = retreat_attempt({{index=2,name="middle",x=20,y=0,type=1,target_map_id=3,script="warp"}})
assert(status=="failed" and reason=="retreat_portal_scripted" and not issued_direction())
retreat_state,status,reason = retreat_attempt({{index=2,name="middle",x=20,y=0,type=1,target_map_id=3,malformed=true}})
assert(status=="failed" and reason=="retreat_portal_invalid" and not issued_direction())
retreat_state,status,reason = retreat_attempt({valid_middle})
assert(status=="running" and reason==nil and retreat_state.portal_wait==40 and commands[#commands]=="up",
    "one exact ordinary static portal may be activated")
world.map_id=4
status,reason=travel.step(retreat_state,ctx,world)
assert(status=="failed" and reason=="unexpected_map" and retreat_state.index==2,
    "a wrong map after activation must not advance or complete the retreat")
world.map_id=2
retreat_state,status,reason = retreat_attempt({valid_middle})
world.map_id=3
status,reason=travel.step(retreat_state,ctx,world)
assert(status=="failed" and retreat_state.index==2, "the same scene generation cannot confirm a retreat portal")
world.map_id=2
retreat_state,status,reason = retreat_attempt({valid_middle})
world.map_id, world.scene_generation=3,9
status,reason,event=travel.step(retreat_state,ctx,world)
assert(status=="running" and event.kind=="portal/confirmed" and retreat_state.index==3,
    "only the declared next map advances the saved retreat leg order")

-- A confirmed NPC dialog stops before planning or advancing an existing mover.
ctx.game.dialog = {dialog_open=true,registered_talk_count=3}
world.map_id, world.scene_generation = 1, 9
local dialog_legs = {{map=1,portal="out",x=100,y=0},{map=2,portal="next",x=20,y=0}}
local dialog_plans, dialog_steps, dialog_events = plans, steps, #captured_events
for _, dialog_state in ipairs({
    travel.new(dialog_legs,3),
    {legs=dialog_legs,goal=3,path=true,mover={last_failure={kind="drop",from=1,to=2}}},
}) do
    commands, held.x, held.jump = {}, "right", true
    status,reason,event = travel.step(dialog_state,ctx,world)
    assert(status=="failed" and reason=="dialog_open" and event.edge==nil
        and plans==dialog_plans and steps==dialog_steps and #captured_events==dialog_events
        and #commands==1 and commands[1]=="stop" and held.x==nil and held.jump==false
        and dialog_state.blocked==nil,
        "dialog-open travel must release input without treating UI interruption as a failed edge")
end
-- An already issued portal only waits for the result; no more directional input.
local pending_state = {legs=dialog_legs,goal=3,portal_wait=12,generation=9,index=1,started=0}
ctx.tick.time, commands, held.y = 12.05, {}, "up"
status,reason = travel.step(pending_state,ctx,world)
assert(status=="running" and pending_state.index==1 and pending_state.portal_wait==12
    and #commands==1 and commands[1]=="stop" and held.y==nil and reason==nil,
    "dialog immediately releases Up without abandoning portal confirmation")
world.map_id, world.scene_generation = 2, 10
status,reason,event = travel.step(pending_state,ctx,world)
assert(status=="running" and event.kind=="portal/confirmed" and pending_state.index==2,
    "observed destination takes precedence over an open dialog")
status,reason = travel.step(pending_state,ctx,world)
assert(status=="failed" and reason=="dialog_open" and #commands==3,
    "a confirmed leg must not start the next leg through a dialog")
ctx.game.dialog = nil

do
    local edge = {kind="portal",from=1,to=2,shortcut_id="verified",name="source",target_name="landing"}
    local shortcut_travel = {legs={{map=1,portal="out",x=100,y=0}},goal=2,
        graph={shortcuts={edge}},mover={},generation=1}
    world = {ready=true,map_id=1,scene_generation=1,character={x=23,y=0,on_ground=true}}
    terrain.portal_stands = function() return {{index=2,x=89}} end
    terrain.platform_at = function() return 1 end
    terrain.plan = function(_, from, target, options)
        assert(from==1 and target==2 and options.start_x==23 and options.goal_x[2]==89,
            "travel must use the observed position and valid exit stand, not the portal center")
        return {edge}
    end
    move.set_path = function(mover, edges) mover.edges, mover.index = edges, 1; return true end
    move.step = function(mover)
        if world.character.x ~= 82 then return "running" end
        mover.index = 2
        return "done"
    end
    local before_events = #captured_events
    status,reason,event = travel.step(shortcut_travel,ctx,world)
    assert(status=="running" and event.kind=="plan" and #captured_events==before_events)
    travel.step(shortcut_travel,ctx,world)
    assert(#captured_events==before_events, "planned or pending shortcuts must not count as traversed")
    world.character.x = 82
    travel.step(shortcut_travel,ctx,world)
    local landed = captured_events[#captured_events]
    assert(#captured_events==before_events+1 and landed.kind=="travel/shortcut_confirmed"
        and landed.data.shortcut_id=="verified" and landed.data.generation==1 and landed.data.x==82,
        "only a completed shortcut edge publishes its observed same-map landing")
end

-- The trapped maze approach adjusts only the fully identified public travel edge.
do
    local prior_world,prior_map=world,ctx.scene.terrain
    local prior_at,prior_stands,prior_plan=terrain.platform_at,terrain.portal_stands,terrain.plan
    local prior_build,prior_set=terrain.build,move.set_path
    local contract={mode="horizontal_jump",sign=1,start_x=1596,launch_x=1696,model_speed=125,
        min_speed=100,runup_distance=100,window_before=8,window_after=4,
        source={platform=13,left=1536,right=1704,y=-475},
        target={platform=12,left=1716,right=1884,y=-475}}
    local function exercise(map_id,mutate,expect,source_index,target_index)
        source_index,target_index=source_index or 13,target_index or 12
        local candidate={kind="horizontal_jump",provenance="derived_horizontal",from=source_index,to=target_index,
            x=1696,destination=1724,rise=0,directional_launch={
                mode=contract.mode,sign=contract.sign,start_x=contract.start_x,launch_x=contract.launch_x,
                model_speed=contract.model_speed,min_speed=contract.min_speed,runup_distance=contract.runup_distance,
                window_before=contract.window_before,window_after=contract.window_after,
                source={platform=source_index,left=1536,right=1704,y=-475},
                target={platform=target_index,left=1716,right=1884,y=-475}}}
        mutate(candidate)
        local original_min_speed=candidate.directional_launch.min_speed
        local g={model={stand_height=20},platforms={[source_index]={left=1536,right=1704},[target_index]={left=1716,right=1884}}}
        terrain.build=function() return g end
        terrain.platform_at=function() return 13 end
        terrain.portal_stands=function() return {{index=target_index,x=3109}} end
        terrain.plan=function() return {candidate} end
        move.set_path=function(mover,edges) mover.edges,mover.index=edges,1;return true end
        world={ready=true,map_id=map_id,scene_generation=9,character={x=1696,y=-475,on_ground=true}}
        ctx.scene.terrain.status="available";ctx.scene.terrain.navigation={};ctx.scene.terrain.portals={}
        local state=travel.new({{map=map_id,portal="dun00",x=3109,y=128}},105040000)
        local before=#captured_events
        local status,_,event=travel.step(state,ctx,world)
        assert(status=="running" and event and event.kind=="plan",tostring(status)..":"..tostring(event and event.reason))
        local got=state.mover.edges[1].directional_launch
        assert((got.start_x==1654)==expect and (got.runup_distance==42)==expect)
        assert(got.launch_x==1696 and got.min_speed==original_min_speed and got.window_before==8 and got.window_after==4)
        assert((#captured_events==before+1 and captured_events[#captured_events].kind=="travel/trap_runup_adjusted")==expect)
    end
    exercise(106010100,function() end,true)
    exercise(106010100,function() end,true,8,3)
    exercise(106010100,function(edge) edge.destination=1725 end,false)
    exercise(106010100,function(edge) edge.directional_launch.min_speed=99 end,false)
    exercise(106010000,function() end,false)
    terrain.build,terrain.platform_at,terrain.portal_stands,terrain.plan,move.set_path=
        prior_build,prior_at,prior_stands,prior_plan,prior_set
    world,ctx.scene.terrain=prior_world,prior_map
end

-- Reciprocal native gates settle neutrally after confirmed arrival, before one Up.
do
    local prior_build,prior_at,prior_stands,prior_plan=terrain.build,terrain.platform_at,terrain.portal_stands,terrain.plan
    local prior_world,prior_terrain,prior_character=world,ctx.scene.terrain,ctx.game.character
    local graph={platforms={{left=-200,right=3000,segments={-200,3000,0,0}}},model={stand_height=20}}
    terrain.build=function() return graph end
    terrain.platform_at=function() return 1 end
    terrain.portal_stands=function(_,x) return {{index=1,x=x}} end
    terrain.plan=function() error("settling test should not need a route") end
    ctx.game.character={movement={},physics={velocity={x=0,y=0}}}
    ctx.scene.terrain.status="available";ctx.scene.terrain.navigation={}
    local function reciprocal_case(reverse,wrong_expected)
        world={ready=true,map_id=100,scene_generation=1,character={x=-109,y=0,on_ground=true}}
        ctx.scene.terrain.portals={{name="west00",type=2,x=-109,y=0,target_map_id=200,target_name="east00",script=""}}
        local state=travel.new({{map=100,portal="west00",x=-109,y=0},{map=200,portal="east00",x=2828,y=275},
            {map=wrong_expected and 999 or 100,portal="dun00",x=3109,y=128}},300)
        ctx.tick.time=50
        assert(travel.step(state,ctx,world)=="running" and state.portal_wait==50 and commands[#commands]=="up")
        world={ready=true,map_id=200,scene_generation=2,character={x=2828,y=275,on_ground=true}}
        ctx.scene.terrain.portals={{name="east00",type=2,x=2828,y=275,target_map_id=reverse and 999 or 100,
            target_name=reverse and "other" or "west00",script=""}}
        ctx.tick.time=50.1
        local _,_,confirmed=travel.step(state,ctx,world)
        assert(confirmed.kind=="portal/confirmed" and state.reciprocal_entry~=nil)
        ctx.tick.time=50.2
        travel.step(state,ctx,world)
        if reverse or wrong_expected then
            assert(commands[#commands]=="up", "non-reciprocal or unexpected-route exits retain immediate activation")
        else
            assert(commands[#commands]~="up" and state.reciprocal_settling==50.2
                and held.x==nil and held.y==nil and not held.jump)
            ctx.tick.time=50.6;world.character.on_ground=false;travel.step(state,ctx,world)
            assert(state.reciprocal_settling==nil and commands[#commands]~="up",
                "losing ground resets the neutral interval")
            ctx.tick.time=50.7;world.character.on_ground=true;travel.step(state,ctx,world)
            assert(state.reciprocal_settling==50.7)
            ctx.tick.time=51.59;travel.step(state,ctx,world)
            assert(commands[#commands]~="up", "reciprocal gate waits a fresh full neutral interval")
            ctx.tick.time=51.61;travel.step(state,ctx,world)
            assert(commands[#commands]=="up" and state.portal_wait==51.61,
                "reciprocal gate submits exactly one Up after grounded stationary settling")
            local settled=captured_events[#captured_events]
            assert(settled.kind=="travel/reciprocal_portal_settled" and settled.data.delay>=0.9
                and settled.data.source_name=="west00" and settled.data.portal=="east00")
        end
    end
    reciprocal_case(false)
    reciprocal_case(true)
    reciprocal_case(false,true)
    terrain.build,terrain.platform_at,terrain.portal_stands,terrain.plan=prior_build,prior_at,prior_stands,prior_plan
    world,ctx.scene.terrain,ctx.game.character=prior_world,prior_terrain,prior_character
end

-- #652: a new ordinary-ground-portal request may take over one uniquely
-- confirmed near-bottom rope attachment, but only until actual contact.
do
    local prior_at, prior_stands, prior_plan = terrain.platform_at, terrain.portal_stands, terrain.plan
    local prior_set = move.set_path
    local handoff_graph = {
        model={rope_grab=76},
        ropes={{index=9,x=50,y1=20,y2=100,platforms={}}},
        platforms={
            {index=1,left=40,right=60,segments={40,60,102,102}},
            {index=2,left=400,right=600,segments={400,600,102,102}},
        },
    }
    terrain.platform_at = original_at
    terrain.portal_stands = function() return {{index=2,x=500}} end
    local handoff_plans = 0
    terrain.plan = function(_, from, target, options)
        handoff_plans = handoff_plans + 1
        assert(from==1 and target==2 and options.start_x==50 and next(options.blocked)==nil)
        return {{kind="walk",from=1,to=2}}
    end
    move.set_path = function(mover, edges) mover.edges,mover.index=edges,1;return true end
    local function new_handoff(character)
        world={ready=true,map_id=1,scene_generation=7,character=character}
        return {legs={{map=1,portal="ordinary",x=500,y=102}},goal=2,index=1,
            graph=handoff_graph,mover={},generation=7}
    end
    local function down_count()
        local count=0
        for _,command in ipairs(commands) do if command=="down" then count=count+1 end end
        return count
    end

    commands,held.x,held.y,held.jump={},nil,nil,false
    ctx.tick.time,ctx.game.dialog=50,nil
    local handoff=new_handoff({x=50,y=91,on_ground=false,on_rope=true})
    local before_events=#captured_events
    status,reason,event=travel.step(handoff,ctx,world)
    assert(status=="running" and reason==nil and event==nil and handoff.rope_start
        and handoff.rope_start.rope==9 and handoff.rope_start.platform==1 and not handoff.path
        and held.y=="down" and down_count()==1,
        "a fresh ordinary route may submit one Down from one verified near-bottom rope")
    local started=captured_events[#captured_events]
    assert(#captured_events==before_events+1 and started.kind=="travel/rope_start"
        and started.data.phase=="descend" and started.data.map==1 and started.data.map_id==1
        and started.data.index==1 and started.data.rope==9 and started.data.platform==1)
    ctx.tick.time,world.character.y=50.1,96
    assert(travel.step(handoff,ctx,world)=="running" and down_count()==1 and not handoff.path,
        "the startup handoff must not resubmit Down while the same rope remains confirmed")
    ctx.tick.time=50.2
    world.character={x=50,y=102,on_ground=true,on_rope=false}
    status,reason,event=travel.step(handoff,ctx,world)
    assert(status=="running" and reason==nil and event.kind=="plan" and handoff.path
        and not handoff.rope_start and handoff_plans==1 and down_count()==1 and held.y==nil,
        "planning starts only after actual unique ground contact")
    local grounded=captured_events[#captured_events]
    assert(grounded.kind=="travel/rope_start" and grounded.data.phase=="grounded"
        and grounded.data.map==1 and grounded.data.map_id==1 and grounded.data.index==1 and grounded.data.rope==9
        and grounded.data.platform==1 and grounded.data.x==50 and grounded.data.y==102)

    local function assert_no_start(character, mutate, message)
        commands,held.x,held.y,held.jump={},nil,nil,false
        ctx.tick.time,ctx.game.dialog=60,nil
        local candidate=new_handoff(character)
        if mutate then mutate(candidate) end
        travel.step(candidate,ctx,world)
        assert(not candidate.rope_start and down_count()==0 and held.y==nil,message)
    end
    assert_no_start({x=50,y=91,on_ground=false,on_rope=nil},nil,
        "unknown rope state must not submit Down")
    assert_no_start({x=50,y=91,on_ground=false,on_rope=false},nil,
        "an ordinary airborne actor is not a rope attachment")
    assert_no_start({x=50,y=91,on_ground=false,on_rope=true},function(candidate)
        world.scene_generation,candidate.generation=nil,nil
    end, "an unknown scene generation cannot authorize startup Down")
    handoff_graph.ropes[2]={index=10,x=51,y1=20,y2=100,platforms={}}
    assert_no_start({x=50,y=91,on_ground=false,on_rope=true},nil,
        "ambiguous rope geometry must not submit Down")
    handoff_graph.ropes[2]=nil
    local original_floor=handoff_graph.platforms[1].segments
    handoff_graph.platforms[1].segments={40,60,98,98}
    assert_no_start({x=50,y=91,on_ground=false,on_rope=true},nil,
        "a platform above the rope tail is not a safe descent landing")
    handoff_graph.platforms[1].segments=original_floor
    assert_no_start({x=50,y=91,on_ground=false,on_rope=true},function(candidate) candidate.retries=1 end,
        "an old route attempt must not be taken over by startup handoff")

    local original_platforms=handoff_graph.platforms
    handoff_graph.platforms={{index=1,left=40,right=600,segments={40,600,102,102}}}
    terrain.portal_stands=function() return {{index=1,x=500}} end
    commands={};ctx.tick.time=61
    local grounded_start=new_handoff({x=100,y=102,on_ground=true,on_rope=false})
    assert(travel.step(grounded_start,ctx,world)=="running" and grounded_start.rope_start_used
        and not grounded_start.path and down_count()==0,
        "the first grounded observation consumes startup handoff eligibility")
    commands={};ctx.tick.time=61.1
    world.character={x=50,y=91,on_ground=false,on_rope=true}
    assert(travel.step(grounded_start,ctx,world)=="running" and not grounded_start.rope_start
        and down_count()==0 and held.y==nil,
        "a later knockback onto the rope in the same leg is not a startup handoff")
    handoff_graph.platforms=original_platforms

    terrain.portal_stands=function() return {} end
    commands={}
    local rope_portal=new_handoff({x=50,y=91,on_ground=false,on_rope=true})
    rope_portal.legs[1].x,rope_portal.legs[1].y=50,50
    travel.step(rope_portal,ctx,world)
    assert(rope_portal.rope_portal and not rope_portal.rope_start and down_count()==0,
        "a rope portal retains its existing start boundary")
    terrain.portal_stands=function() return {{index=2,x=500}} end
    commands={}
    ctx.game.dialog={dialog_open=true}
    local dialog_start=new_handoff({x=50,y=91,on_ground=false,on_rope=true})
    status,reason=travel.step(dialog_start,ctx,world)
    assert(status=="failed" and reason=="dialog_open" and down_count()==0,
        "dialog priority prevents rope startup input")
    ctx.game.dialog=nil

    commands={};ctx.tick.time=70
    local unknown=new_handoff({x=50,y=91,on_ground=false,on_rope=true})
    assert(travel.step(unknown,ctx,world)=="running" and down_count()==1)
    world.character.on_ground=nil;ctx.tick.time=70.1
    assert(travel.step(unknown,ctx,world)=="running" and unknown.rope_start.released and held.y==nil,
        "contradictory or unknown ground contact releases Down even while on_rope remains true")
    world.character.on_rope=nil;ctx.tick.time=70.15
    assert(travel.step(unknown,ctx,world)=="running" and held.y==nil)
    world.character={x=50,y=102,on_ground=true,on_rope=false};ctx.tick.time=70.2
    status,reason,event=travel.step(unknown,ctx,world)
    assert(status=="running" and event.kind=="plan" and down_count()==1,
        "unknown attachment releases input and still accepts later actual landing")

    commands={};ctx.tick.time=80
    local changed=new_handoff({x=50,y=91,on_ground=false,on_rope=true})
    assert(travel.step(changed,ctx,world)=="running" and down_count()==1)
    world.scene_generation=8;ctx.tick.time=80.1
    status,reason=travel.step(changed,ctx,world)
    assert(status=="failed" and reason=="rope_start_scene_changed" and down_count()==1 and held.y==nil,
        "scene change stops the handoff without another Down")

    commands={};ctx.tick.time=90
    local wrong=new_handoff({x=50,y=91,on_ground=false,on_rope=true})
    assert(travel.step(wrong,ctx,world)=="running")
    handoff_graph.ropes[2]={index=10,x=80,y1=20,y2=100,platforms={}}
    world.character.x=80;ctx.tick.time=90.1
    status,reason=travel.step(wrong,ctx,world)
    assert(status=="failed" and reason=="rope_start_position_mismatch" and down_count()==1 and held.y==nil,
        "moving onto another rope stops rather than guessing a descent")
    handoff_graph.ropes[2]=nil

    commands={};ctx.tick.time=95
    local displaced=new_handoff({x=50,y=91,on_ground=false,on_rope=true})
    assert(travel.step(displaced,ctx,world)=="running")
    world.character.y=150;ctx.tick.time=95.1
    status,reason=travel.step(displaced,ctx,world)
    assert(status=="failed" and reason=="rope_start_position_mismatch" and down_count()==1 and held.y==nil,
        "an impossible on-rope position stops the startup handoff")

    commands={};ctx.tick.time=100
    local timed=new_handoff({x=50,y=91,on_ground=false,on_rope=true})
    assert(travel.step(timed,ctx,world)=="running" and down_count()==1)
    ctx.tick.time=timed.rope_start.deadline
    status,reason=travel.step(timed,ctx,world)
    assert(status=="failed" and reason=="rope_start_timeout" and timed.retries==nil
        and timed.edge_retries==nil and down_count()==1 and held.y==nil,
        "an ineffective Down fails once at its geometry-derived deadline without retry")

    commands={};ctx.tick.time=110
    local suspended_start=new_handoff({x=50,y=91,on_ground=false,on_rope=true})
    assert(travel.step(suspended_start,ctx,world)=="running" and suspended_start.rope_start)
    travel.suspend(suspended_start,ctx,false)
    assert(not suspended_start.rope_start and suspended_start.rope_start_used and held.y==nil,
        "overall suspension releases and discards the startup handoff")
    commands={};ctx.tick.time=111
    assert(travel.step(suspended_start,ctx,world)=="running" and down_count()==0 and not suspended_start.rope_start,
        "resuming the same request must not submit a second startup Down")

    terrain.platform_at,terrain.portal_stands,terrain.plan=prior_at,prior_stands,prior_plan
    move.set_path=prior_set
end

do
    local edge={kind="rope_grab",from=1,to=3,x=50,destination=50,rope_index=9}
    local graph={ropes={{index=9,x=50,y1=0,y2=160}}}
    local mover={index=1,edges={edge}}
    local trip={legs={{map=1,portal="ordinary",x=500,y=160}},goal=2,graph=graph,mover=mover,path=true,generation=1}
    world={ready=true,map_id=1,scene_generation=1,character={x=50,y=20,on_ground=false}}
    ctx.tick.time=10
    terrain.platform_at=function(_,x,y) if x==50 and y==160 then return 2 end end
    terrain.portal_stands=function() return {{index=3,x=500}} end
    move.step=function() return "failed","rope_source_mismatch" end
    assert(travel.step(trip,ctx,world)=="running" and trip.edge_recovery.grab_rope==9 and next(trip.blocked or {})==nil)
    ctx.tick.time=10.2
    assert(travel.step(trip,ctx,world)=="running" and held.y==nil, "unknown attachment only waits")
    world.character.on_rope=true
    graph.ropes[2]={index=10,x=51,y1=0,y2=160}
    assert(travel.step(trip,ctx,world)=="running" and held.y==nil, "ambiguous rope must not be probed")
    graph.ropes[2]=nil
    world.character.on_ground=true
    assert(travel.step(trip,ctx,world)=="running" and held.y==nil, "contradictory contact cannot authorize descent")
    world.character.on_ground=false
    trip.rope_portal={index=9}
    assert(travel.step(trip,ctx,world)=="running" and held.y==nil, "do not touch rope portal recovery")
    trip.rope_portal=nil
    local before_events=#captured_events
    assert(travel.step(trip,ctx,world)=="running" and held.y=="down" and not held.jump)
    assert(#captured_events==before_events+1 and captured_events[#captured_events].data.phase=="descend_confirmed_grab"
        and captured_events[#captured_events].data.rope==9)
    world.character.on_rope=nil
    assert(travel.step(trip,ctx,world)=="running" and held.y==nil, "stop again when attachment is no longer known")
    world.character.y,world.character.on_ground=160,true
    terrain.plan=function(_,from,target,opts)
        assert(from==2 and target==3 and next(opts.blocked)==nil)
        return {{kind="walk",from=2,to=3}}
    end
    status,reason,event=travel.step(trip,ctx,world)
    assert(status=="running" and event.kind=="plan" and not trip.edge_recovery and held.y==nil,
        "replan only after actual unambiguous contact and retain the interrupted graph edge")

    local stuck={legs=trip.legs,goal=2,graph=graph,mover={index=1,edges={edge}},path=true,generation=1}
    world.character={x=50,y=20,on_ground=false,on_rope=true}
    ctx.tick.time,commands=30,{}
    assert(travel.step(stuck,ctx,world)=="running")
    ctx.tick.time=30.2; world.character.y=180
    assert(travel.step(stuck,ctx,world)=="running" and held.y==nil, "a nearby X without matching Y is not the intended rope")
    ctx.tick.time=32.99; world.character.y=20
    assert(travel.step(stuck,ctx,world)=="running" and held.y=="down")
    ctx.tick.time=33
    status,reason=travel.step(stuck,ctx,world)
    assert(status=="failed" and reason=="rope_replan_not_grounded" and held.y==nil)
    local down_count=0
    for _, cmd in ipairs(commands) do
        if cmd=="down" then down_count=down_count+1 end
        assert(cmd~="up" and cmd~="jump", "the confirmed-grab recovery must never press Up or Jump")
    end
    assert(down_count==1, "descent must stop at the original deadline")
end

-- The exact East00 door must plan from the upper floor toward its corroborated lower stand.
local lith_platforms={}
for i=1,53 do lith_platforms[i]={index=i,left=-100,right=-90,open_left=true,open_right=true,segments={-100,-90,0,0}} end
lith_platforms[2]={index=2,left=3973,right=5387,open_left=true,open_right=true,
    segments={3973,5175,497,497,5175,5265,497,497,5265,5323,497,497,5323,5387,497,497}}
lith_platforms[53]={index=53,left=5220,right=5310,open_left=true,open_right=true,segments={5220,5310,587,587}}
local lith_graph = {model={stand_height=70},platforms=lith_platforms,ropes={}}
graph = lith_graph
terrain.build = function() return lith_graph end
terrain.portal_stands = original_portal_stands
terrain.platform_at = original_at
local planned_from, planned_to
terrain.plan = function(_,from,to) planned_from,planned_to=from,to;return {{from=from,to=to}} end
ctx.scene.terrain={status="available",navigation={},portals={{name="east00",index=34,type=2,x=5247,y=584,
    target_map_id=104000100,target_name="west00"}}}
ctx.game.character.movement={max_speed=125,max_jump_height=77}
world={ready=true,map_id=104000000,scene_generation=1,character={x=5247,y=497,on_ground=true}}
state=travel.new({{map=104000000,portal="east00",x=5247,y=584},{map=104000100,portal="west00",x=0,y=0}},104000100)
status,reason,event=travel.step(state,ctx,world)
assert(status=="running" and event.kind=="plan" and planned_from==2 and planned_to==53,
    "exact stacked East00 must plan toward the validated lower stand instead of activating above")
-- Unknown local geometry fails closed without an Up or a retry.
lith_graph.platforms[53].segments={5220,5310,588,588}
state=travel.new({{map=104000000,portal="east00",x=5247,y=584}},104000100)
status,reason=travel.step(state,ctx,world)
assert(status=="failed" and reason=="portal_stand_geometry_unconfirmed" and state.retries==nil,
    "geometry mismatch must fail closed without falling back to the upper stand: "..tostring(status).."/"..tostring(reason))

terrain.portal_stands = original_portal_stands
terrain.platform_at=original_at
move.new, move.set_path, move.step = original_new, original_set, original_step
terrain.build, terrain.platform_at, terrain.plan = original_build, original_at, original_plan
io_module.event = original_event
print("travel tests ok")
