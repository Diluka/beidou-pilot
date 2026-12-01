package.path = "bot/?.lua;" .. package.path
local move = require("lib.move")
local terrain = require("lib.terrain")
local platform_at = terrain.platform_at
terrain.platform_at = function() return 1 end
local direction
player = nil
game = {player = {
    move = function(value) assert(value == nil or value == "left" or value == "right"); direction = value; return true end,
    jump = function(value) assert(value == false); return true end,
    status = function() return {} end,
    stop = function() error("mover must not call player.stop") end,
}}
local ctx = {tick = {time = 0, index = 0}, game = game}
local function step(...)
    ctx.tick.index = ctx.tick.index + 1
    return move.step(...)
end
local world = {character = {x = 0, y = 0, on_ground = true}}
local mover = move.new({})
assert(move.set_path(mover, {{kind = "walk", destination = 100}}))
assert(step(mover, ctx, world) == "running" and direction == "right")
world.character.x = 90
assert(step(mover, ctx, world) == "done" and direction == nil)
world.character.x = 0
assert(move.set_path(mover, {{kind = "walk", destination = 100}}))
assert(step(mover, ctx, world) == "running")
ctx.tick.time = 2
assert(step(mover, ctx, world) == "running" and direction == nil)
assert(step(mover, ctx, world) == "running")
ctx.tick.time = 4
local status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "no_progress" and direction == nil)
assert(move.set_path(mover, {{kind = "unknown", destination = 100}}))
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "unsupported_edge")
assert(move.set_path(mover, {{kind = "walk", destination = 100}}))
assert(step(mover, ctx, world) == "running")
move.stop(mover)
assert(direction == nil)
assert(move.set_path(mover, {{kind = "walk"}}))
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "invalid_edge" and direction == nil)
assert(move.set_path(mover, {{kind = "walk", destination = 1000}}))
for attempt = 1, 2 do
    for i = 0, 10 do
        ctx.tick.time = 20 + (attempt - 1) * 11 + i
        world.character.x = i * 6
        status, reason = step(mover, ctx, world)
    end
end
assert(status == "failed" and reason == "timeout" and direction == nil)
local action
local supported = true
game.player.move = function(value) direction = value; return true end
game.player.jump = function(value) if value == false then action = nil; return true else action = "jump"; return supported end end
local function begin(edge)
    edge.to = edge.to or 1
    ctx.tick.time = 0
    world.character = {x = 0, y = 0, on_ground = true}
    assert(move.set_path(mover, {edge}))
end
game.character = {physics = {x = 0, velocity = {x = 0}}}
local up_count, up_mode = 0, nil
game.player.move = function(value, mode)
    direction = value
    if value == "up" then up_count, up_mode = up_count + 1, mode end
    return true
end
terrain.platform_at = function(_, x) return x < 500 and 1 or 2 end
world.ready, world.map_id, world.scene_generation = true, 1, 7
local portal_edge = {kind="portal", shortcut_id="verified", from=1, to=2, x=10, y=100,
    destination=1000, target_y=200, map_id=1, name="source", target_name="target",
    activation="up", timeout=3, landing_radius=40}
begin(portal_edge)
world.character.y = 100
assert(step(mover, ctx, world) == "running" and direction == nil, "portal first aligns and releases movement")
ctx.tick.time = 0.2
local vertical_ready, awaited = false, 0
ctx.tick.await_slot = function(slot)
    assert(slot == "move_y")
    awaited = awaited + 1
    return vertical_ready
end
assert(step(mover, ctx, world) == "running" and mover.portal_phase == "settle" and up_count == 0 and awaited == 1,
    "protected Y conflict arms runtime wait without advancing the portal phase")
vertical_ready = true
assert(step(mover, ctx, world) == "running" and direction == "up" and up_count == 1 and up_mode == "protected",
    "portal submits protected Up exactly once after waking")
ctx.tick.await_slot = nil
assert(step(mover, ctx, world) == "running" and direction == nil, "portal releases Up on the next tick")
world.character.x, world.character.y, world.character.on_ground = 1000, 190, false
assert(step(mover, ctx, world) == "running", "airborne arrival is not accepted early")
world.character.y, world.character.on_ground = 200, true
assert(step(mover, ctx, world) == "done" and up_count == 1 and direction == nil,
    "portal completes only after landing on the verified target")

up_count = 0
begin(portal_edge)
world.character.y, world.ready, world.map_id, world.scene_generation = 100, true, 1, 7
assert(step(mover, ctx, world) == "running")
ctx.tick.time = 0.2
assert(step(mover, ctx, world) == "running" and up_count == 1)
assert(step(mover, ctx, world) == "running" and direction == nil)
ctx.tick.time = 3.3
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "portal_timeout" and up_count == 1 and direction == nil)
assert(mover.last_failure.kind == "portal" and mover.last_failure.shortcut_id == "verified"
    and mover.last_failure.portal_target_y == 200)
assert(step(mover, ctx, world) == "failed" and up_count == 1, "failed portal never triggers again")

up_count = 0
begin(portal_edge)
world.character.y, world.scene_generation = 100, 7
assert(step(mover, ctx, world) == "running")
ctx.tick.time = 0.2
assert(step(mover, ctx, world) == "running" and up_count == 1)
world.scene_generation = 8
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "scene_changed" and direction == nil and up_count == 1)

-- #662 exact c245b9e: the verified in-map market shortcut aligns to hp01_1
-- x=5801 before landing on hp01 x=-377. Trusted speed 125 proves that progress
-- after ten seconds is still the same active approach, while the otherwise
-- identical no-speed sample retains the old ten-second bound.
do
    local saved_platform_at=terrain.platform_at
    terrain.platform_at=function() return 1 end
    local exact_portal={kind="portal",shortcut_id="market-in-map",from=1,to=2,
        x=5801,y=454,destination=-377,target_y=274,map_id=100000000,
        activation="up",timeout=3,landing_radius=40}
    local function start_exact(speed)
        local direct=move.new({})
        assert(move.set_path(direct,{exact_portal}))
        world.ready,world.map_id,world.scene_generation=true,100000000,25
        world.character={x=3672.5,y=454,on_ground=true}
        game.character={physics={x=3672.5,velocity={x=0,y=0}}}
        if speed~=nil then game.character.movement={max_speed=speed} end
        ctx.tick.time=0;direction=nil;up_count=0
        assert(step(direct,ctx,world)=="running" and direction=="right")
        return direct
    end

    local direct=start_exact(125)
    local budget=10+2*math.abs(5801-3672.5)/125
    world.character.x=4925;game.character.physics.x=4925;ctx.tick.time=10.1
    assert(step(direct,ctx,world)=="running" and direction=="right",
        "continued progress after ten seconds must not fail the verified long alignment")
    assert(math.abs(direct.edge_timeout-budget)<0.001 and direct.edge_timeout<120,
        "the exact portal snapshots one distance-scaled alignment budget")
    for _,sample in ipairs({{14,5422.5},{17,5797.5}}) do
        ctx.tick.time,world.character.x=sample[1],sample[2]
        game.character.physics.x=sample[2]
        assert(step(direct,ctx,world)=="running")
    end
    assert(direct.portal_phase=="settle" and direction==nil)
    world.character.x=5770;game.character.physics.x=5770;ctx.tick.time=17.05
    assert(step(direct,ctx,world)=="running" and direct.portal_phase=="align"
        and direct.edge_timeout==budget and direct.edge_started==0,
        "settle drift on the same active edge returns to align without refreshing its budget")
    world.character.x=5801;game.character.physics.x=5801;ctx.tick.time=17.1
    assert(step(direct,ctx,world)=="running" and direct.portal_phase=="settle")
    ctx.tick.time=17.3
    assert(step(direct,ctx,world)=="running" and direct.portal_phase=="release" and up_count==1,
        "the exact stand submits the verified portal once after settling")
    ctx.tick.time=17.31
    assert(step(direct,ctx,world)=="running" and direct.portal_phase=="waiting" and up_count==1,
        "the longer align budget does not replay an already submitted portal")
    move.stop(direct)

    direct=start_exact(nil)
    assert(direct.edge_timeout==10,"missing speed keeps the original ten-second bound")
    world.character.x=4925;game.character.physics.x=4925;ctx.tick.time=10.1
    status,reason=step(direct,ctx,world)
    assert(status=="failed" and reason=="timeout" and direction==nil,
        "distance alone cannot extend alignment without a positive trusted speed")

    direct=start_exact(125)
    ctx.tick.time=2.1
    status,reason=step(direct,ctx,world)
    assert(status=="failed" and reason=="no_progress" and direction==nil,
        "the distance budget does not weaken the two-second no-progress guard")

    direct=start_exact(125)
    terrain.platform_at=function() return 2 end
    ctx.tick.time=.1
    status,reason=step(direct,ctx,world)
    assert(status=="failed" and reason=="landing_mismatch" and direction==nil,
        "a long approach budget still requires the exact source platform")
    terrain.platform_at=saved_platform_at
    game.character={physics={x=0,velocity={x=0,y=0}}}
end
terrain.platform_at = function() return 1 end
world.ready, world.map_id, world.scene_generation = nil, nil, nil

game.player.move = function(value) direction = value; return true end
begin({kind = "jumpup", x = 0, destination = 0, rise = 30})
assert(step(mover, ctx, world) == "running" and action == "jump")
ctx.tick.time = 0.1; world.character.y = -11; world.character.on_ground = false
assert(step(mover, ctx, world) == "running" and direction == nil and action == nil)
world.character.x = 30; world.character.on_ground = true
assert(step(mover, ctx, world) == "done")
game.character = {physics = {x = 0, velocity = {x = 0}}}
begin({kind = "downjump", x = 0, destination = 0})
assert(step(mover, ctx, world) == "running" and direction == "down" and action == nil,
    "hold Down for one tick before submitting Jump")
assert(step(mover, ctx, world) == "running" and direction == "down" and action == "jump",
    "submit Jump only after Down is already held")
ctx.tick.time = 0.4; world.character.on_ground = false; world.character.y = 11
assert(step(mover, ctx, world) == "running" and direction == nil and action == nil)
world.character.on_ground = true
assert(step(mover, ctx, world) == "done")
begin({kind = "downjump", x = 0, destination = 0, to = 2})
assert(step(mover, ctx, world) == "running" and direction == "down" and action == nil,
    "hold Down for one tick before a mismatched landing")
assert(step(mover, ctx, world) == "running" and direction == "down" and action == "jump")
ctx.tick.time = 0.4; world.character.on_ground = false; world.character.y = 11
assert(step(mover, ctx, world) == "running" and direction == nil and action == nil)
world.character.on_ground = true
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "landing_mismatch" and direction == nil and action == nil)
assert(mover.last_failure.reason == "landing_mismatch" and mover.last_failure.kind == "downjump"
    and mover.last_failure.to == 2 and mover.last_failure.landing_platform == 1
    and mover.last_failure.landing_x == world.character.x and mover.last_failure.landing_y == world.character.y,
    "failed movement retains edge and observed landing details")
begin({kind = "downjump", x = 0, destination = 0})
assert(mover.last_failure == nil, "a new path clears previous diagnostic details")
assert(step(mover, ctx, world) == "running" and direction == "down" and action == nil)
assert(step(mover, ctx, world) == "running" and direction == "down" and action == "jump")
move.stop(mover)
assert(direction == nil and action == nil)
begin({kind = "drop", destination = 100})
assert(step(mover, ctx, world) == "running")
assert(step(mover, ctx, world) == "running" and direction == "right")
ctx.tick.time = 0.4; world.character.x = 40; world.character.on_ground = false
assert(step(mover, ctx, world) == "running" and direction == nil)
world.character.x, world.character.y, world.character.on_ground = 100, 11, true
assert(step(mover, ctx, world) == "done")
begin({kind = "rope", x = 0, destination = 0, rise = -100})
assert(step(mover, ctx, world) == "running" and direction == "up")
world.character.y = -80; world.character.on_ground = false
assert(step(mover, ctx, world) == "running" and direction == "up")
ctx.tick.time = 0.4
assert(step(mover, ctx, world) == "running" and direction == "up")
world.character.y = -100; world.character.on_ground = true
assert(step(mover, ctx, world) == "done" and direction == nil)
begin({kind = "rope", x = 0, destination = 0, rise = -100, to = 2, from = 1})
for attempt = 1, 2 do
    step(mover, ctx, world)
    ctx.tick.time = ctx.tick.time + 2
    status, reason = step(mover, ctx, world)
end
assert(status == "failed" and reason == "no_progress" and direction == nil)
for _, edge in ipairs({{kind="jumpup",x=0,destination=0,rise=50}, {kind="drop",destination=100}}) do
    begin(edge)
    step(mover, ctx, world)
    ctx.tick.time = edge.kind == "drop" and 12 or 10
    status, reason = step(mover, ctx, world)
    assert(status == "failed" and reason == "timeout" and direction == nil and action == nil)
end
begin({kind="jumpup",x=0,destination=0,rise=50,to=2})
step(mover, ctx, world)
world.character.on_ground = false; world.character.y = -11
step(mover, ctx, world)
world.character.on_ground = true
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "landing_mismatch" and direction == nil)
begin({kind="rope",x=0,destination=0,rise=-100})
for attempt = 1, 2 do
    step(mover, ctx, world)
    world.character.x = 7
    status, reason = step(mover, ctx, world)
    world.character.x = 0
end
assert(status == "failed" and reason == "rope_mismatch" and direction == nil)
begin({kind="jumpup",x=0,destination=0,rise=50})
supported = false
step(mover, ctx, world)
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "unsupported_edge" and direction == nil)
begin({kind="rope",x=0,destination=0,rise=-100,to=2,from=1})
step(mover, ctx, world)
ctx.tick.time = 10
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "timeout" and direction == nil)
begin({kind="drop",destination=100})
step(mover, ctx, world)
ctx.tick.time = 0.4; world.character.y = 20; world.character.on_ground = false
step(mover, ctx, world)
assert(step(mover, ctx, world) == "running")
ctx.tick.time = 12
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "timeout" and direction == nil)
supported = true
begin({kind="jumpup",x=0,destination=0,rise=50})
assert(step(mover, ctx, world) == "running" and action == "jump")
assert(move.set_path(mover, {{kind="rope",destination=0,rise=-100}}))
assert(step(mover, ctx, world) == "running" and action == nil)
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "invalid_edge" and action == nil)
begin({kind="jumpup",x=0,destination=0,rise=50})
assert(step(mover, ctx, world) == "running" and action == "jump")
move.stop(mover)
assert(action == nil and direction == nil and mover.status == "done")
move.stop(mover)
assert(action == nil and direction == nil and mover.status == "done")
local reused = {{kind="drop",destination=100}}
begin(reused[1])
assert(move.set_path(mover, reused))
step(mover, ctx, world)
ctx.tick.time = 9
assert(move.set_path(mover, reused))
assert(step(mover, ctx, world) == "running")
ctx.tick.time = 10
assert(step(mover, ctx, world) == "running")
begin({kind="jumpup",x=0,destination=0,rise=50})
step(mover, ctx, world)
world.character.on_ground = false; world.character.y = -11
step(mover, ctx, world)
world.character.x = 30; world.character.y = 0; world.character.on_ground = true
assert(step(mover, ctx, world) == "done")
begin({kind="jumpup",x=0,destination=0,rise=50})
step(mover, ctx, world)
world.character.on_ground = false; world.character.y = -11
step(mover, ctx, world)
world.character.y = -30
assert(step(mover, ctx, world) == "running")
world.character.on_ground = true
assert(step(mover, ctx, world) == "done")
begin({kind="jumpup",x=0,destination=0})
step(mover, ctx, world)
world.character.on_ground = false; world.character.y = -11
step(mover, ctx, world)
world.character.on_ground = true; world.character.x = 30
assert(step(mover, ctx, world) == "done")
begin({kind="drop",destination=100})
world.character.on_ground = nil
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "character_unavailable" and direction == nil)
begin({kind="rope",x=0,destination=0,rise=-100})
game.player.move = function(value) direction = value; return value == nil end
step(mover, ctx, world)
status, reason = step(mover, ctx, world)
assert(status == "failed" and reason == "unsupported_edge" and direction == nil)
local draft_action, committed_action, draft_direction, committed_direction
game.player.move = function(value) draft_direction = value; return true end
game.player.jump = function(value) if value == false then draft_action = nil; return true else draft_action = "jump"; return true end end
game.player.status = function() return {input_action = draft_action} end
local function commit_tick()
    committed_action, committed_direction = draft_action, draft_direction
    ctx.tick.index = ctx.tick.index + 1
end
begin({kind="jumpup",x=0,destination=0,rise=50})
assert(move.step(mover, ctx, world) == "running")
commit_tick()
assert(committed_action == "jump" and committed_direction == nil)
assert(move.set_path(mover, {{kind="jumpup",x=0,destination=0,rise=50,to=1}}))
assert(move.step(mover, ctx, world) == "running")
assert(move.step(mover, ctx, world) == "running")
commit_tick()
assert(committed_action == nil and committed_direction == nil)
assert(move.step(mover, ctx, world) == "running")
commit_tick()
assert(committed_action == "jump" and committed_direction == nil)
assert(move.step(mover, ctx, world) == "running")
move.stop(mover)
move.stop(mover)
assert(move.set_path(mover, {{kind="jumpup",x=0,destination=0,rise=50,to=1}}))
assert(move.step(mover, ctx, world) == "running")
commit_tick()
assert(committed_action == nil and committed_direction == nil)
assert(move.step(mover, ctx, world) == "running")
commit_tick()
assert(committed_action == "jump" and committed_direction == nil)
-- stop is the first mover call in this new tick.
move.stop(mover)
assert(move.set_path(mover, {{kind="jumpup",x=0,destination=0,rise=50,to=1}}))
assert(move.step(mover, ctx, world) == "running")
assert(move.step(mover, ctx, world) == "running")
commit_tick()
assert(committed_action == nil and committed_direction == nil)
assert(move.step(mover, ctx, world) == "running")
commit_tick()
assert(committed_action == "jump" and committed_direction == nil)
move.stop(mover)
draft_action = "attack" -- another caller replaces the stopped input
assert(move.set_path(mover, {{kind="walk",destination=100}}))
assert(move.step(mover, ctx, world) == "running")
commit_tick()
assert(committed_action == "attack")
assert(move.step(mover, ctx, world) == "running")
assert(draft_action == "attack" and draft_direction == "right")
commit_tick()
begin({kind="jumpup",x=0,destination=0,rise=50})
assert(move.step(mover, ctx, world) == "running")
commit_tick()
move.stop(mover)
draft_action = "jump" -- another caller owns this new jump
assert(move.set_path(mover, {{kind="walk",destination=100}}))
assert(move.step(mover, ctx, world) == "running")
commit_tick()
assert(committed_action == "jump")
for _, mode in ipairs({"character", "edge"}) do
    mover = move.new({})
    begin({kind="jumpup",x=0,destination=0,rise=50})
    assert(move.step(mover,ctx,world)=="running")
    commit_tick()
    assert(committed_action=="jump")
    if mode == "character" then world.character.on_ground=nil else mover.edges[1].destination=nil end
    status,reason=move.step(mover,ctx,world)
    assert(status=="failed" and reason==(mode=="character" and "character_unavailable" or "invalid_edge"))
    world.character.on_ground=true
    assert(move.set_path(mover,{{kind="jumpup",x=0,destination=0,rise=50,to=1}}))
    assert(move.step(mover,ctx,world)=="running")
    commit_tick()
    assert(committed_action==nil and committed_direction==nil)
    assert(move.step(mover,ctx,world)=="running")
    commit_tick()
    assert(committed_action=="jump")
end
terrain.platform_at = platform_at
game.character = {physics={velocity={x=0}}}
game.player.move = function(value) direction = value; return true end
game.player.jump = function(value) if value == false then return true else return true end end
mover = move.new({platforms={
    {left=-100,right=100,segments={-100,100,0,0}},
    {left=-100,right=100,segments={-100,100,-100,-100}},
}})
begin({kind="jumpup",x=0,destination=0,rise=100,to=2})
step(mover, ctx, world)
assert(direction == nil)
world.character.on_ground=false; world.character.y=-100
assert(step(mover, ctx, world)=="running")
assert(step(mover, ctx, world)=="running")
world.character.on_ground=true
assert(step(mover, ctx, world)=="done")
begin({kind="jumpup",x=0,destination=0,rise=100,to=2})
step(mover,ctx,world)
world.character.on_ground=false; world.character.y=-11
step(mover,ctx,world)
world.character.on_ground=true; world.character.y=0
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="landing_mismatch")
begin({kind="drop",destination=0,to=1})
world.character.y=-100
step(mover,ctx,world)
ctx.tick.time=0.4; world.character.on_ground=false; world.character.y=0
step(mover,ctx,world)
world.character.on_ground=true
assert(step(mover,ctx,world)=="done")
begin({kind="drop",destination=0,to=2})
step(mover,ctx,world)
ctx.tick.time=0.4; world.character.on_ground=false
step(mover,ctx,world)
world.character.on_ground=true
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="landing_mismatch")
mover.graph.platforms[1].segments = {-100,100,-100,100}
begin({kind="drop",destination=0,to=2})
step(mover,ctx,world)
ctx.tick.time=0.4; world.character.x=11; world.character.y=11
assert(step(mover,ctx,world)=="running")
assert(step(mover,ctx,world)=="running") -- slope movement is not an airborne landing
world.character.on_ground=false
step(mover,ctx,world)
world.character.on_ground=true
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="landing_mismatch")
begin({kind="rope",x=0,destination=0,rise=-100,to=2,from=1})
step(mover,ctx,world)
world.character.y=-80; world.character.on_ground=false
assert(step(mover,ctx,world)=="running" and direction=="up")
world.character.y=-100; world.character.on_ground=true
assert(step(mover,ctx,world)=="done" and direction==nil)
begin({kind="rope",x=0,destination=0,rise=-100,to=3,from=1})
step(mover,ctx,world)
world.character.y=-80; world.character.on_ground=false
assert(step(mover,ctx,world)=="running")
world.character.y=-100; world.character.on_ground=true
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="landing_mismatch" and direction==nil)
-- Use real platform lookup: a step can pass near a platform while airborne.
local step_edge = {kind="step", from=1, to=2, destination=30}
mover = move.new({platforms={
    {left=0,right=20,segments={0,20,0,12}},
    {left=25,right=40,segments={25,40,24,24}},
    {left=0,right=50,segments={0,50,100,100}},
}})
local action_released
game.player.jump = function(value) if value == false then action_released = true end; return true end
for _, landing in ipairs({{30,24,"done"}, {30,100,"failed"}, {20,12,"failed"}}) do
    action_released = false
    begin(step_edge)
    assert(step(mover,ctx,world)=="running")
    world.character.x, world.character.y, world.character.on_ground = 30,24,false
    assert(step(mover,ctx,world)=="running" and mover.index==1, "airborne near target is not a landing")
    world.character.x, world.character.y, world.character.on_ground = landing[1],landing[2],true
    status,reason=step(mover,ctx,world)
    assert(status==landing[3] and direction==nil)
    if status=="failed" then assert(reason=="landing_mismatch" and mover.index==1 and action_released) end
end
begin(step_edge)
assert(step(mover,ctx,world)=="running")
world.character.x, world.character.y = 20,12
assert(step(mover,ctx,world)=="running", "descending a source slope is not arrival")
world.character.x, world.character.y = 30,24
world.character.on_ground = nil
assert(step(mover,ctx,world)=="running", "an unknown ground state cannot confirm arrival")
world.character.on_ground = true
assert(step(mover,ctx,world)=="done", "a grounded crossing needs no airborne sample")
begin(step_edge)
assert(step(mover,ctx,world)=="running")
world.character.x, world.character.y = 30,100
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="landing_mismatch", "a missed airborne sample cannot hide the wrong platform")
assert(move.set_path(mover, {{kind="step", destination=30}}))
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="invalid_edge", "a step needs a target platform")
-- Captured overlap: p125 approaches x=1220.5 from the right at full walk
-- speed. Accepting the position alone launches a moving jump onto p85.
local real = assert(terrain.build(dofile("bot/test/fixtures/map_102000000.lua").navigation))
local edge = {kind="jumpup", from=125, to=86, x=1220.5, destination=1220.5, rise=54.5}
for _, landing in ipairs({{1188,1824,86}, {1162,1852,85}, {1216,1800,87}}) do
    mover = move.new(real)
    local launch = landing[3]==86 and 1183 or 1220.5
    begin({kind="jumpup", from=125, to=86, x=launch, destination=launch})
    game.character = {physics={velocity={x=-125}}}
    game.player.jump = function(value) if value == false then action = nil; return true else action = "jump"; return true end end
    action = nil
    world.character.x, world.character.y = 1237,1875
    assert(step(mover,ctx,world)=="running" and direction=="left")
    world.character.x = math.floor(launch + 6)
    assert(step(mover,ctx,world)=="running" and not direction and not action,
        "release the approach direction and brake on the source platform before jumping")
    assert(step(mover,ctx,world)=="running" and not direction and not action,
        "another Lua tick is not proof that the approach velocity has dissipated")
    world.character.x, game.character.physics.velocity.x = math.floor(launch + 5),0
    assert(step(mover,ctx,world)=="running" and action=="jump" and direction==nil,
        "a vertical overlap jump must not steer toward a fractional probe coordinate")
    world.character.y, world.character.on_ground = 1858,false
    assert(step(mover,ctx,world)=="running" and not action)
    world.character.x, world.character.y, world.character.on_ground = landing[1],landing[2],true
    assert(terrain.platform_at(real,landing[1],landing[2],20)==landing[3])
    status,reason=step(mover,ctx,world)
    if landing[3]==edge.to then assert(status=="done")
    else assert(status=="failed" and reason=="landing_mismatch") end
    assert(direction==nil and action==nil)
end
-- Unknown speed is not proof of rest; a never-settling approach remains bounded.
for _, physics in ipairs({{}, {velocity={x=-125}}}) do
    mover = move.new(real)
    begin(edge)
    game.character = {physics=physics}
    world.character.x, world.character.y = 1220,1875
    status,reason=step(mover,ctx,world)
    if physics.velocity then
        assert(status=="running" and not direction and not action)
        ctx.tick.time=10.01
        status,reason=step(mover,ctx,world)
        assert(reason=="timeout")
    else assert(reason=="character_unavailable") end
    assert(status=="failed" and not direction and not action)
end
local drop_platforms = {}
for index = 1, 7 do
    drop_platforms[index] = {left=500,right=500,segments={500,500,0,0}}
end
drop_platforms[5] = {left=-200,right=-130,segments={-200,-130,485,485}}
drop_platforms[7] = {left=-133,right=0,segments={-133,0,469,469}}
local drop_graph = {platforms=drop_platforms}
local natural_drop = {kind="drop",from=7,to=5,x=-133,destination=-175.5,rise=16,provenance="native_drop"}
game.character={physics={velocity={x=-80,y=60}}}
mover = move.new(drop_graph)
begin(natural_drop)
world.character = {x=-93,y=469,on_ground=true}
ctx.tick.time = 0
assert(step(mover,ctx,world)=="running" and direction=="left" and mover.launch_x==nil)
ctx.tick.time = 0.4; world.character.x = -135
assert(step(mover,ctx,world)=="running" and direction=="left" and mover.launch_x==nil,
    "a drop keeps moving past the source edge while still grounded")
ctx.tick.time = 0.8; world.character.x = -150
assert(step(mover,ctx,world)=="running" and direction=="left",
    "a drop does not stop merely for reaching the edge coordinate")
ctx.tick.time = 1; world.character.y = 480
assert(step(mover,ctx,world)=="running" and direction==nil and mover.phase=="wait" and mover.launch_x==nil,
    "a grounded descent signal releases movement without claiming a real launch")
assert(step(mover,ctx,world)=="running" and not mover.airborne,
    "a grounded height change alone cannot confirm a landing")
ctx.tick.time = 1.1; world.character.on_ground = false
assert(step(mover,ctx,world)=="running" and mover.airborne and mover.launch_x==-150
    and mover.launch_y==480 and mover.launch_source=="airborne_observation"
    and mover.launch_velocity_x==-80 and mover.launch_velocity_y==60,
    "drop launch diagnostics begin at the first observed airborne tick")
ctx.tick.time = 1.2
world.character.x, world.character.y, world.character.on_ground = -160, 485, true
assert(terrain.platform_at(drop_graph,world.character.x,world.character.y,20)==5)
assert(step(mover,ctx,world)=="done" and direction==nil,
    "a grounded landing on platform 5 within 20px of destination completes the drop")

-- #707 captured geometry: the route starts on a long slope whose remote y is
-- only 5.4px above the landing, although the local lip-to-floor drop is 11.65px.
-- A real airborne sample followed by unique target contact in the existing
-- 20px x window completes on that first contact instead of waiting for 10px
-- relative to the stale remote start_y.
local remote_drop_graph = {platforms={
    {left=1953,right=2255.05,segments={1953,2255.05,646,652.25}},
    {left=1900,right=1930,segments={1900,1930,658.477,658.477}},
}}
local remote_drop = {kind="drop",from=1,to=2,x=1953,destination=1910.5,rise=12.477,
    provenance="native_drop"}
local function remote_pose(x,y,on_ground,vx,vy,time)
    world.character={x=x,y=y,on_ground=on_ground}
    game.character={physics={velocity={x=vx,y=vy}}}
    ctx.tick.time=time
    return step(mover,ctx,world)
end
mover=move.new(remote_drop_graph);begin(remote_drop)
assert(remote_pose(2255.05,652.25,true,-5.5,.2,0)=="running" and mover.start_y==652.25)
assert(remote_pose(1946.13,646,true,-125,0,.1)=="running" and direction=="left")
assert(remote_pose(1938.63,646.9,false,-124.97,60,.2)=="running"
    and mover.phase=="wait" and mover.airborne and direction==nil)
status,reason=remote_pose(1927.22,657.65,true,-64.87,1.47,.3)
assert(status=="done" and not reason and mover.index==2 and direction==nil,
    "unique target contact after observed flight completes the short drop")

-- Equal-distance target projections are not enough to identify the intended
-- landing platform, even with flight evidence and an in-range x coordinate.
local ambiguous_drop_graph={platforms={remote_drop_graph.platforms[1],
    remote_drop_graph.platforms[2],
    {left=1900,right=1930,segments={1900,1930,658.477,658.477}}}}
mover=move.new(ambiguous_drop_graph);begin(remote_drop)
remote_pose(2255.05,652.25,true,-5.5,.2,0)
remote_pose(1938.63,646.9,false,-124.97,60,.2)
status,reason=remote_pose(1927.22,657.65,true,-64.87,1.47,.3)
assert(status=="failed" and reason=="landing_mismatch" and direction==nil,
    "ambiguous target contact remains a failed landing")

-- #712 captured geometry: the character starts on the flat part of platform 19,
-- then gains more than 10px of y while still grounded on its unique terminal
-- slope. That slope contact is not flight and must keep the drop moving.
local slope_drop_graph={platforms={
    {left=-2070,right=360,segments={-2070,-540,1365,1365,-540,360,1365,1305}},
    {left=-1360,right=-541,segments={-1360,-726,1198,1198,-726,-541,1198,1357}},
    {left=-730,right=-700,segments={-730,-700,1218,1218}},
}}
local slope_drop={kind="drop",from=2,to=1,x=-549,destination=-506.5,rise=167,
    provenance="native_drop"}
local function start_slope_drop(graph)
    mover=move.new(graph);begin(slope_drop)
    return remote_pose(-1116,1198,true,125,0,0)
end
assert(start_slope_drop(slope_drop_graph)=="running" and direction=="right")
local slope_platform,slope_match=terrain.platform_at(slope_drop_graph,-712,1210,20,true)
assert(slope_platform==2 and slope_match.ambiguous and #slope_match.candidates==2
    and slope_match.candidates[2].distance-slope_match.candidates[1].distance>.001,
    "the captured source remains uniquely closest despite a floor 8px below")
status,reason=remote_pose(-712,1210,true,135,116,.3)
assert(status=="running" and not reason and mover.phase=="launch" and direction=="right"
    and not mover.airborne and mover.launch_x==nil,
    "a unique grounded source slope keeps moving after the remote 10px height delta")
status,reason=remote_pose(-535,1280,false,125,120,.4)
assert(status=="running" and not reason and mover.phase=="wait" and direction==nil
    and mover.airborne and mover.launch_x==-535 and mover.launch_source=="airborne_observation",
    "the first real airborne sample still hands the drop to landing wait")

-- Ambiguous or non-source ground contact still releases conservatively; without
-- an airborne sample, later target contact cannot be promoted to success.
local ambiguous_slope_graph={platforms={slope_drop_graph.platforms[1],
    slope_drop_graph.platforms[2],slope_drop_graph.platforms[3],
    {left=-1360,right=-541,segments={-1360,-726,1198,1198,-726,-541,1198,1357}}}}
start_slope_drop(ambiguous_slope_graph)
assert(remote_pose(-712,1210,true,135,116,.3)=="running"
    and mover.phase=="wait" and direction==nil and not mover.airborne,
    "an ambiguous source projection releases instead of assuming ground support")
start_slope_drop(slope_drop_graph)
assert(remote_pose(-506.5,1365,true,125,120,.3)=="running"
    and mover.phase=="wait" and direction==nil and not mover.airborne)
assert(remote_pose(-506.5,1365,true,0,0,.4)=="running" and mover.phase=="wait",
    "missed airborne observation on another platform remains unconfirmed")
start_slope_drop(slope_drop_graph)
assert(remote_pose(-2500,1210,true,125,120,.3)=="running"
    and mover.phase=="wait" and direction==nil and not mover.airborne,
    "unknown grounded projection keeps the conservative release")

mover = move.new(drop_graph)
begin(natural_drop)
world.character = {x=-93,y=469,on_ground=true}
ctx.tick.time = 0; step(mover,ctx,world)
ctx.tick.time = 0.4; world.character.x = -135; world.character.on_ground = false
assert(step(mover,ctx,world)=="running" and direction==nil)
ctx.tick.time = 0.8
world.character.x, world.character.y, world.character.on_ground = -140, 485, true
assert(terrain.platform_at(drop_graph,world.character.x,world.character.y,20)==5)
status, reason = step(mover,ctx,world)
assert(status=="failed" and reason=="landing_mismatch" and direction==nil,
    "a landing more than 20px from the target point is rejected")

mover = move.new(drop_graph)
begin(natural_drop)
world.character = {x=-93,y=469,on_ground=true}
ctx.tick.time = 0; step(mover,ctx,world)
ctx.tick.time = 0.4; world.character.x = -135; world.character.on_ground = false
step(mover,ctx,world)
ctx.tick.time = 0.8
world.character.x, world.character.y, world.character.on_ground = -90, 469, true
status, reason = step(mover,ctx,world)
assert(status=="failed" and reason=="landing_mismatch" and direction==nil,
    "landing on the source platform is rejected")

mover = move.new(drop_graph)
begin(natural_drop)
world.character = {x=-93,y=469,on_ground=true}
ctx.tick.time = 0; step(mover,ctx,world)
ctx.tick.time = 2
assert(step(mover,ctx,world)=="running" and mover.retries==1 and direction==nil,
    "a stalled edge retries once after clearing direction")
ctx.tick.time = 2.1
assert(step(mover,ctx,world)=="running" and direction=="left")
ctx.tick.time = 4.2
status, reason = step(mover,ctx,world)
assert(status=="failed" and reason=="no_progress" and direction==nil
    and mover.last_failure.launch_x==nil and mover.last_failure.launch_source==nil,
    "a drop that never leaves the ground must not report a launch")

-- A rejected Down+Jump fails promptly rather than waiting for the full edge deadline.
local down_fixture=assert(terrain.build(dofile("bot/test/fixtures/map_103010000.lua").navigation))
mover=move.new(down_fixture)
begin({kind="downjump",from=32,to=39,x=450,destination=450,rise=810})
world.character={x=445,y=696,on_ground=true}
game.character={physics={x=445,velocity={x=0,y=0}}}
ctx.tick.time=0;direction,action=nil,nil
assert(step(mover,ctx,world)=="running" and direction=="down")
ctx.tick.time=.04;assert(step(mover,ctx,world)=="running" and action=="jump")
ctx.tick.time=.4;assert(step(mover,ctx,world)=="running" and direction==nil and action==nil)
ctx.tick.time=.85;status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="downjump_unavailable" and direction==nil and action==nil
    and mover.last_failure.phase=="wait" and mover.last_failure.velocity_y==0,
    "a grounded rejected downjump must fail with diagnostics")

-- A downjump must wait for horizontal approach momentum to settle before Down+Jump.
local downjump_graph = {platforms={
    {left=534,right=765,segments={534,765,365,365}},
    {left=546,right=714,segments={546,714,425,425}},
}}
mover = move.new(downjump_graph)
begin({kind="downjump",from=1,to=2,x=630,destination=630,rise=60})
world.character.x,world.character.y = 495,365
world.character.on_ground = true
game.character.physics = {x=495,velocity={x=87}}
direction,action = nil,nil
assert(step(mover,ctx,world)=="running" and direction=="right" and action==nil)
ctx.tick.time=0.1
world.character.x,game.character.physics.x,game.character.physics.velocity.x = 624,624,125
assert(step(mover,ctx,world)=="running" and direction==nil and action==nil,
    "release horizontal input but do not launch while the actor is still moving")
ctx.tick.time=0.2
world.character.x,game.character.physics.x,game.character.physics.velocity.x = 632,632,68
assert(step(mover,ctx,world)=="running" and direction==nil and action==nil,
    "continued drift must not consume the downjump action")
ctx.tick.time=0.3
world.character.x,game.character.physics.x,game.character.physics.velocity.x = 630.4,630.4,0.25
assert(step(mover,ctx,world)=="running" and direction=="down" and action==nil,
    "commit Down for a tick after horizontal velocity settles")
ctx.tick.time=0.333
assert(step(mover,ctx,world)=="running" and direction=="down" and action=="jump",
    "issue Jump on a later tick while Down is already held")
ctx.tick.time=0.7
world.character.y,world.character.on_ground = 373,false
assert(step(mover,ctx,world)=="running" and direction==nil and action==nil)
ctx.tick.time=0.8
world.character.x,world.character.y,world.character.on_ground = 630,425,true
assert(terrain.platform_at(downjump_graph,world.character.x,world.character.y,20)==2)
assert(step(mover,ctx,world)=="done" and direction==nil and action==nil,
    "a grounded landing on p13 completes the downjump")

mover=move.new(downjump_graph)
begin({kind="downjump",from=1,to=2,x=630,destination=630,rise=60})
world.character.x,world.character.y = 630,365
game.character=nil
assert(step(mover,ctx,world)=="running" and direction==nil and action==nil)
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="character_unavailable" and direction==nil and action==nil,
    "downjump must fail closed when horizontal velocity is unavailable")

game.character=nil

local function drive_directional_launch(edge,y)
    game.character={movement={max_speed=125,max_jump_height=77.00625},physics={velocity={x=0,y=0}}}
    world.character={x=edge.x,y=y,on_ground=true}
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach" and action==nil)
    world.character.x=mover.runup_target;ctx.tick.time=ctx.tick.time+.1
    local approach_status,approach_reason=step(mover,ctx,world)
    assert(approach_status=="running" and mover.phase=="directional_settle" and action==nil,
        string.format("approach %s %s phase=%s detail=%s x=%s y=%s",tostring(approach_status),
            tostring(approach_reason),tostring(mover.phase),tostring(mover.runup_failure_detail),
            tostring(world.character.x),tostring(world.character.y)))
    ctx.tick.time=ctx.tick.time+.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_runup" and action==nil)
    game.character.physics.velocity.x=mover.runup_sign*125
    world.character.x=mover.runup_launch_x-mover.runup_sign*8;ctx.tick.time=ctx.tick.time+.1
    assert(step(mover,ctx,world)=="running" and action=="jump"
        and direction==mover.runup_direction)
end

local map10000 = assert(terrain.build(dofile("bot/test/fixtures/map_10000.lua").navigation))
local horizontal_edge = assert(terrain.plan(map10000, 4, 10, {speed=125}))[1]
mover = move.new(map10000)
begin(horizontal_edge)
ctx.tick.time=0; direction,action=nil,nil
game.player.move = function(value) direction=value; return true end
game.player.jump = function(value) if value == false then action=nil; return true else action="jump"; return true end end
drive_directional_launch(horizontal_edge,365)
assert(mover.runup_contract_source=="planner" and mover.runup_min_speed==100,
    "horizontal jumps consume the planner launch contract")
ctx.tick.time=0.4; world.character.x,world.character.y,world.character.on_ground = horizontal_edge.x+14,320,false
assert(step(mover,ctx,world)=="running" and direction=="right")
ctx.tick.time=0.7; world.character.x=horizontal_edge.destination-4
assert(step(mover,ctx,world)=="running" and direction==nil and action==nil,
    "release horizontal input at the landing strip and release Jump after launch")
world.character.x,world.character.y,world.character.on_ground = horizontal_edge.destination,485,true
assert(terrain.platform_at(map10000,world.character.x,world.character.y,20)==horizontal_edge.to)
assert(step(mover,ctx,world)=="done" and direction==nil,
    "complete a horizontal jump only after landing on its target platform")

-- Defend against a caller-supplied rejected contract even though terrain.plan
-- now filters these jumps. Fail once and preserve the diagnostic without Jump.
local narrow_graph=assert(terrain.build({model=map10000.model,terrain_left=0,terrain_right=88,
    platforms={
        {index=1,left=0,right=24,open_left=true,open_right=true,segments={0,24,100,100}},
        {index=2,left=48,right=88,open_left=true,open_right=true,segments={48,88,100,100}},
    },walls={},ropes={},candidates={walk={},step={},jumpup={},drop={},rope={}}}))
local narrow_edge={kind="horizontal_jump", from=1, to=2, x=18, destination=54, rise=0,
    directional_launch={mode="horizontal_jump", direction="right", sign=1, model_speed=100,
        model_jump_height=75, source={platform=1,x=18,y=100,left=0,right=24},
        target={platform=2,node=2,x=54,y=100,left=48,right=88},
        launch_x=16,corridor_left=0,corridor_right=24,available_distance=8,unavailable="insufficient_space"}}
mover=move.new(narrow_graph);begin(narrow_edge)
world.character={x=narrow_edge.x,y=100,on_ground=true};game.character=nil
ctx.tick.time=0;direction,action="right",nil
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="runup_unavailable" and direction==nil and action==nil
    and mover.last_failure.detail=="insufficient_space" and mover.last_failure.attempts==1
    and mover.last_failure.launch_contract_source=="planner"
    and mover.last_failure.launch_direction=="right"
    and mover.last_failure.runup_launch_x==16
    and mover.last_failure.runup_available_distance==8,
    "planned insufficient runup fails once, releases inputs, and retains its corridor")

-- Captured town failures: grounded on the requested platform despite drifting
-- 37/38px from the steering point. The platform, not proximity, proves landing.
for _,case in ipairs({{4695,4665,4628,-56},{3345,3315,3277,183}}) do
    local source_x,destination,landing,y=table.unpack(case)
    local fixture_graph=assert(terrain.build(dofile("bot/test/fixtures/map_100000000.lua").navigation))
    local from,to = source_x==4695 and 23 or 15, source_x==4695 and 25 or 12
    assert(terrain.platform_at(fixture_graph,landing,y,20)==to, "observed landing belongs to the captured platform")
    mover=move.new(fixture_graph)
    local captured_edge=assert(terrain.plan(fixture_graph,from,to,{speed=125,max_jump_height=77.00625}))[1]
    assert(captured_edge.x==source_x and captured_edge.destination==destination)
    begin(captured_edge)
    drive_directional_launch(captured_edge,y-60)
    world.character={x=destination,y=y-10,on_ground=false};ctx.tick.time=.4
    assert(step(mover,ctx,world)=="running", "airborne is not success")
    world.character={x=landing,y=y,on_ground=true};ctx.tick.time=.5
    assert(step(mover,ctx,world)=="done", "grounded on target despite steering point drift")
end

-- Exact #488 db2e2b2: a sampled tick can cross the 4px post-launch window while
-- retaining full run speed. Accept that one modeled tick on both left/right edges.
do
    local town=assert(terrain.build(dofile("bot/test/fixtures/map_100000000.lua").navigation))
    local left_edge=assert(terrain.plan(town,27,29,{speed=125,max_jump_height=77.00625}))[1]
    assert(left_edge.kind=="jumpup" and left_edge.directional_launch.direction=="left"
        and math.abs(left_edge.directional_launch.launch_x-3664.6748)<.001)
    local mirror=assert(terrain.build({model=town.model,terrain_left=-6338,terrain_right=-3458,
        platforms={
            {index=1,left=-6338,right=-3638,open_left=true,open_right=true,
                segments={-6338,-3638,454,454}},
            {index=2,left=-3638,right=-3458,open_left=true,open_right=true,
                segments={-3638,-3458,394,394}},
        },walls={},ropes={},candidates={walk={},step={},
            jumpup={1,2,-3644,-3628,60},drop={},rope={}}}))
    local right_edge=assert(terrain.plan(mirror,1,2,{speed=125,max_jump_height=77.00625}))[1]
    assert(right_edge.kind=="jumpup" and right_edge.directional_launch.direction=="right")

    local function execute_sampled_edge(graph,edge,start_x,landing_x)
        mover=move.new(graph);begin(edge)
        ctx.tick.time,ctx.tick.delta=0,.1;direction,action=nil,nil
        game.character={movement={max_speed=125,max_jump_height=77.00625},
            physics={velocity={x=0,y=0}}}
        world.character={x=start_x,y=454,on_ground=true}
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach")
        world.character.x=edge.directional_launch.start_x;ctx.tick.time=.1
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_settle")
        ctx.tick.time=.2
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_runup")
        game.character.physics.velocity.x=edge.directional_launch.sign*125
        world.character.x=edge.directional_launch.launch_x-edge.directional_launch.sign*10.5
        ctx.tick.time,ctx.tick.delta=.3,.1
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_runup"
            and action==nil)
        world.character.x=edge.directional_launch.launch_x+edge.directional_launch.sign*5.7
        ctx.tick.time,ctx.tick.delta=.43,.13
        assert(step(mover,ctx,world)=="running" and mover.phase=="launch"
            and action=="jump" and direction==edge.directional_launch.direction
            and mover.runup_window_after_effective>5.7,
            "one modeled tick past the nominal window must launch instead of blocking the edge")
        world.character.x=edge.directional_launch.launch_x+edge.directional_launch.sign*12
        world.character.y,world.character.on_ground=424,false
        ctx.tick.time,ctx.tick.delta=.48,.05
        assert(step(mover,ctx,world)=="running")
        game.character.physics.velocity.x=0
        world.character.x,world.character.y,world.character.on_ground=landing_x,394,true
        ctx.tick.time,ctx.tick.delta=.58,.1
        assert(step(mover,ctx,world)=="done" and mover.last_failure==nil
            and direction==nil and action==nil,
            "the adjacent directional edge must complete without being blocked or routing away")
    end
    execute_sampled_edge(town,left_edge,3755,3539)
    execute_sampled_edge(mirror,right_edge,-3755,-3539)
    ctx.tick.delta=.03
end

-- R58: keep the ordinary launch window, but skip the early samples that
-- miss the near lip when a later sample on the same foothold is viable.
do
    local saved_platform_at,saved_jump,saved_scene=terrain.platform_at,game.player.jump,ctx.scene
    local saved_map,saved_generation,saved_delta=world.map_id,world.scene_generation,ctx.tick.delta
    terrain.platform_at=platform_at
    for _,sign in ipairs({1,-1}) do
        local function strip(index,id,a,b,y1,y2)
            if sign<0 then a,b,y1,y2=-b,-a,y2,y1 end
            return {index=index,left=a,right=b,segments={a,b,y1,y2},foothold_ids={id},
                open_left=true,open_right=true}
        end
        local navigation={model={stand_height=70,wall_margin=12,min_platform_width=16,jump_rise=75,
            drop_min=4,drop_max=65,rope_grab=76},terrain_left=-1300,terrain_right=1300,
            walls={},ropes={},candidates={walk={},step={},jumpup={},drop={},rope={}},platforms={
                strip(1,569,129,349,-2879,-2877.035714285714),strip(2,518,35,73,-2908,-2901),
                strip(3,503,14,46,-2587,-2582),
            }}
        -- Keep the original first support's slope and its right-hand neighbour.
        local source=navigation.platforms[1]
        source.segments=sign==1 and {129,241,-2879,-2878,241,349,-2878,-2877}
            or {-349,-241,-2877,-2878,-241,-129,-2878,-2879}
        source.foothold_ids=sign==1 and {569,570} or {570,569}
        local graph=assert(terrain.build(navigation))
        local edge=assert(terrain.plan(graph,1,2,{speed=125,max_jump_height=77.00625}))[1]
        assert(edge.kind=="horizontal_jump" and edge.x==137*sign and edge.destination==65*sign)
        local launches,update=0,2000
        game.player.jump=function(value)
            if value==false then action=nil;return true end
            launches=launches+1;action="jump";return true
        end
        local function sample(x,y,vel,dt,ground,fh,omit)
            ctx.tick.time,ctx.tick.delta=ctx.tick.time+dt,dt
            update=update+1
            local display_x,display_y=math.floor(x+.5)*sign,math.floor(y+.5)
            world.character={x=display_x,y=display_y,on_ground=ground,on_rope=false}
            game.character={x=display_x,y=display_y,on_ground=ground,on_rope=false,native_updates=update,
                movement={model="v17_normal_continuous_v1",max_speed=125,max_jump_height=77.00625},
                physics={x=x*sign,y=y,on_ground=ground,step_ms=30,update_id=update,
                    support_foothold_id=not omit and fh or nil,velocity={x=vel*sign,y=0}}}
            return step(mover,ctx,world)
        end
        local function start_runup()
            mover=move.new(graph);begin(edge);launches,direction,action=0,nil,nil
            world.map_id,world.scene_generation=101000000,5
            ctx.scene={map_id=101000000,scene_generation=5,terrain={navigation=navigation}}
            local x=edge.directional_launch.start_x*sign
            local y=-2879+(x-129)/112
            assert(sample(x,y,0,.03,true,569)=="running")
            assert(sample(x,y,0,.03,true,569)=="running" and mover.phase=="directional_settle")
            assert(sample(x,y,0,.03,true,569)=="running" and mover.phase=="directional_runup")
            assert(sample(145.5002,-2878.8527,-124.99501783614,.03,true,569)=="running" and launches==0)
        end
        local function launch_sample(x,omit,dt)
            return sample(x,-2879+(x-129)/112,-124.99501783614,dt or .03,true,569,omit)
        end
        start_runup()
        local approach=sign==1 and "left" or "right"
        assert(launch_sample(141.75038920633)=="running" and launches==0 and direction==approach,
            "first R58 sample misses the target lip; keep the direction but do not jump")
        assert(launch_sample(138.00053867125)=="running" and launches==0 and direction==approach,
            "one more native step is still short; keep the same direction")
        assert(launch_sample(134.25068813616)=="running" and launches==1 and mover.phase=="flight")
        assert(sample(72,-2904,-125,.03,false,nil)=="running")
        assert(sample(69.83,-2901.584,-120,.03,true,518)=="done" and launches==1 and direction==nil and action==nil)

        start_runup()
        assert(launch_sample(141.75038920633)=="running" and launches==0)
        assert(launch_sample(134.25068813616,false,.06)=="running" and launches==1,
            "missing one observation still launches at the next admissible near-lip sample")
        assert(sample(30,-2584.5,-120,.03,false,nil)=="running")
        local failure,reason=sample(28.423,-2584.746,23.50,.03,true,503)
        assert(failure=="failed" and reason=="landing_mismatch" and launches==1 and direction==nil and action==nil,
            "a later command does not relax actual landing or add a retry")

        start_runup()
        assert(launch_sample(136.5,false,.06)=="running" and launches==1,
            "the first observed frame already within reference reach jumps without waiting")
        move.stop(mover)
        start_runup()
        assert(launch_sample(141.75038920633,true)=="running" and launches==1,
            "unknown native support retains original jump timing")
        move.stop(mover)
        start_runup()
        assert(launch_sample(141.75038920633,false,.08)=="running" and launches==1,
            "an already slow callback must not wait for a narrow late window")
        move.stop(mover)
        start_runup()
        assert(launch_sample(141.75038920633)=="running" and launches==0)
        local result,cause=sample(127,-2880,-125,.09,false,nil)
        assert(result=="failed" and cause=="runup_unavailable" and launches==0 and direction==nil,
            "a missed observation must not widen the launch window or jump after leaving the support")

        -- Native geometry retains both segments, but omits the first segment's
        -- unsafe ID. The compact list must not be treated as a segment index.
        source.segments=sign==1 and {129,142,-2879,-2878.884,142,349,-2878.884,-2877}
            or {-349,-142,-2877,-2878.884,-142,-129,-2878.884,-2879}
        source.foothold_ids={569}
        start_runup()
        assert(launch_sample(142)=="running" and launches==1,
            "incomplete segment IDs retain the original launch timing")
        move.stop(mover)
    end
    terrain.platform_at,game.player.jump,ctx.scene=saved_platform_at,saved_jump,saved_scene
    world.map_id,world.scene_generation,ctx.tick.delta=saved_map,saved_generation,saved_delta
end

-- The captured 103020000 bridge is a modeled directional jump, not a widened drop.
local forest_graph=assert(terrain.build(dofile("bot/test/fixtures/map_103020000.lua").navigation))
local forest_path=assert(terrain.plan(forest_graph,3,5,{speed=125,max_jump_height=77.00625,
    drop_policy="conservative"}))
local forest_bridge
for _,edge in ipairs(forest_path) do
    if edge.from==1 and edge.to==4 then forest_bridge=edge;break end
end
assert(forest_bridge and forest_bridge.kind=="horizontal_jump"
    and forest_bridge.provenance=="native_drop_promoted")
mover=move.new(forest_graph);begin(forest_bridge);ctx.tick.time=0;direction,action=nil,nil
drive_directional_launch(forest_bridge,575)
world.character={x=3560,y=650,on_ground=false};ctx.tick.time=.5
assert(step(mover,ctx,world)=="running")
world.character={x=forest_bridge.destination,y=755,on_ground=true};ctx.tick.time=.8
assert(step(mover,ctx,world)=="done" and direction==nil and action==nil,
    "the promoted bridge completes only on captured platform 4 and releases inputs")
mover=move.new(forest_graph);begin(forest_bridge);ctx.tick.time=0;direction,action=nil,nil
drive_directional_launch(forest_bridge,575)
world.character={x=3540,y=620,on_ground=false};ctx.tick.time=.5
assert(step(mover,ctx,world)=="running")
world.character={x=3540,y=575,on_ground=true};ctx.tick.time=.8
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="landing_mismatch" and direction==nil and action==nil,
    "the promoted bridge must reject a source-platform landing and release inputs")

local wrong_landing_graph = assert(terrain.build({model=map10000.model,terrain_left=-100,terrain_right=70,
    platforms={
        {index=1,left=-100,right=20,open_left=true,open_right=true,segments={-100,20,100,100}},
        {index=2,left=40,right=70,open_left=true,open_right=true,segments={40,70,90,90}},
        {index=3,left=40,right=70,open_left=true,open_right=true,segments={40,70,100,100}},
    },walls={},ropes={},candidates={walk={},step={},jumpup={},drop={},rope={}}}))
mover = move.new(wrong_landing_graph)
local wrong_edge=assert(terrain.plan(wrong_landing_graph,1,2,{speed=125}))[1]
begin(wrong_edge)
drive_directional_launch(wrong_edge,100)
world.character.x,world.character.y,world.character.on_ground = 30,50,false
ctx.tick.time=.4;assert(step(mover,ctx,world)=="running")
world.character.x,world.character.y,world.character.on_ground = 50,100,true
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="landing_mismatch" and direction==nil,
    "a horizontal jump landing on a different platform must fail explicitly")

-- Current-main map 100040000 counterexample: the derived P25->P27 jump landed on P15.
-- The fixture proves platform identity; it does not claim the static plan is physically executable.
local town_graph=assert(terrain.build(dofile("bot/test/fixtures/map_100040000.lua").navigation))
local town_edge=assert(terrain.plan(town_graph,25,27,{speed=125,max_jump_height=77.00625}))[1]
assert(town_edge.kind=="horizontal_jump" and town_edge.provenance=="derived_horizontal")
mover=move.new(town_graph)
begin(town_edge)
ctx.tick.time=0;direction,action=nil,nil
drive_directional_launch(town_edge,893.61538461538)
world.character={x=130,y=850,on_ground=false};ctx.tick.time=.4
assert(step(mover,ctx,world)=="running")
world.character={x=85,y=1037,on_ground=true};ctx.tick.time=.5
status,reason=step(mover,ctx,world)
local town_failure=mover.last_failure
assert(status=="failed" and reason=="landing_mismatch" and town_failure.landing_platform==15
    and town_failure.landing_distance<0.1 and town_failure.landing_ambiguous==false
    and #town_failure.landing_candidates==1)
assert(town_failure.provenance=="derived_horizontal" and town_failure.source_left==174
    and town_failure.source_right==484 and town_failure.target_left==-927 and town_failure.target_right==113)
assert(town_failure.runup_launch_x==town_edge.directional_launch.launch_x
    and town_failure.launch_x==town_edge.directional_launch.launch_x+8
    and town_failure.launch_y==893.61538461538 and town_failure.launch_speed==125
    and town_failure.launch_source=="jump_command" and town_failure.launch_velocity_x==-125
    and town_failure.launch_velocity_y==0 and town_failure.launch_contract_source=="planner"
    and town_failure.launch_direction=="left" and town_failure.launch_min_speed==100,
    "wrong-platform failures must retain the planned corridor and actual launch")

-- Per-edge diagnostics must not leak a successful jump launch into a later walk/step failure.
for _,next_kind in ipairs({"walk","step"}) do
    local chained_graph=assert(terrain.build({model=map10000.model,terrain_left=-100,terrain_right=120,
        platforms={
            {index=1,left=-100,right=20,open_left=true,open_right=true,segments={-100,20,100,100}},
            {index=2,left=40,right=70,open_left=true,open_right=true,segments={40,70,90,90}},
            {index=3,left=80,right=120,open_left=true,open_right=true,segments={80,120,90,90}},
        },walls={},ropes={},candidates={walk={},step={},jumpup={},drop={},rope={}}}))
    mover=move.new(chained_graph)
    local chained_jump=assert(terrain.plan(chained_graph,1,2,{speed=125}))[1]
    assert(move.set_path(mover,{
        chained_jump,
        {kind=next_kind,from=2,to=3,x=60,destination=100,provenance="native_"..next_kind},
    }))
    game.player.move=function(value) direction=value;return true end
    game.player.jump=function(value) if value == false then action=nil else action="jump" end;return true end
    ctx.tick.time=0
    drive_directional_launch(mover.edges[1],100)
    world.character={x=30,y=50,on_ground=false};ctx.tick.time=.4
    assert(step(mover,ctx,world)=="running")
    world.character={x=50,y=90,on_ground=true};ctx.tick.time=.5
    assert(step(mover,ctx,world)=="running" and mover.index==2 and mover.launch_x==4)
    game.player.move=function(value) direction=value;return false end
    status,reason=step(mover,ctx,world)
    local chained_failure=mover.last_failure
    assert(status=="failed" and reason=="unsupported_edge" and chained_failure.kind==next_kind)
    assert(chained_failure.provenance=="native_"..next_kind
        and chained_failure.source_left==40 and chained_failure.target_right==120
        and chained_failure.launch_x==nil and chained_failure.launch_y==nil
        and chained_failure.launch_speed==nil and chained_failure.launch_source==nil
        and chained_failure.launch_min_speed==nil
        and chained_failure.runup_target==nil and chained_failure.actual_platform==nil
        and chained_failure.grab_start_phase==nil and chained_failure.phase==nil,
        "walk/step failures must contain only diagnostics from their own edge")
end
-- Edge/character validation failures must reset diagnostics before their early return.
for _,case in ipairs({
    {edge={kind="bogus",from=2,to=3,x=60,destination=100,provenance="invalid_kind"},reason="unsupported_edge"},
    {edge={kind="walk",from=2,to=3,x=60,provenance="missing_destination"},reason="invalid_edge"},
    {edge={kind="walk",from=2,to=3,x=60,destination=100,provenance="missing_character"},
        reason="character_unavailable",missing_character=true},
}) do
    local graph=assert(terrain.build({model=map10000.model,terrain_left=-100,terrain_right=120,
        platforms={
            {index=1,left=-100,right=20,open_left=true,open_right=true,segments={-100,20,100,100}},
            {index=2,left=40,right=70,open_left=true,open_right=true,segments={40,70,90,90}},
            {index=3,left=80,right=120,open_left=true,open_right=true,segments={80,120,90,90}},
        },walls={},ropes={},candidates={walk={},step={},jumpup={},drop={},rope={}}}))
    local first=assert(terrain.plan(graph,1,2,{speed=125}))[1]
    mover=move.new(graph);assert(move.set_path(mover,{first,case.edge}))
    game.player.move=function(value) direction=value;return true end
    game.player.jump = function(value) if value == false then action=nil;return true else action="jump";return true end end
    ctx.tick.time=0;action,direction=nil,nil;drive_directional_launch(first,100)
    world.character={x=30,y=50,on_ground=false};ctx.tick.time=.4;assert(step(mover,ctx,world)=="running")
    world.character={x=48,y=90,on_ground=true};ctx.tick.time=.5
    assert(step(mover,ctx,world)=="running" and mover.index==2 and mover.launch_x==4)
    if case.missing_character then world.character=nil end
    status,reason=step(mover,ctx,world)
    local failure=mover.last_failure
    assert(status=="failed" and reason==case.reason and failure.provenance==case.edge.provenance
        and failure.launch_x==nil and failure.launch_y==nil and failure.launch_source==nil
        and failure.runup_target==nil and failure.runup_launch_x==nil
        and failure.launch_contract_source==nil and failure.phase==nil,
        "edge and character precondition failures must not leak prior launch diagnostics")
end

-- Directional jumpup retreats on the source platform, then measures speed across ticks.
terrain.platform_at = function(_, _, y) return y < -5 and 2 or 1 end
game.player.move = function(value) direction = value; return true end
game.player.jump = function(value) if value == false then action = nil; return true else action = "jump"; return true end end
local function planned_jumpup(sign,distance,speed,rise)
    local extent=distance+8
    local left,right=sign==1 and -extent or -100,sign==1 and 100 or extent
    local target_left,target_right=sign==1 and 32 or -80,sign==1 and 80 or -32
    local graph=assert(terrain.build({model=map10000.model,terrain_left=-120,terrain_right=120,
        platforms={
            {index=1,left=left,right=right,open_left=true,open_right=true,segments={left,right,0,0}},
            {index=2,left=target_left,right=target_right,open_left=true,open_right=true,
                segments={target_left,target_right,-(rise or 10),-(rise or 10)}},
        },walls={},ropes={},candidates={walk={},step={},
            jumpup={1,2,0,sign*40,rise or 10},drop={},rope={}}}))
    local edge=assert(terrain.plan(graph,1,2,{speed=speed or 50,max_jump_height=77.00625}))[1]
    assert(edge.kind=="jumpup" and edge.directional_launch)
    return graph,edge
end

-- #654: the native client needs one more 3.75px frame plus 9.825px of
-- neutral braking at speed 125. Only a raised jumpup whose planned start is
-- in the native 8px outer-edge band may release up to 14px early, and only
-- with measured outward velocity and enough original runway left.
do
    local directional_platform_stub=terrain.platform_at
    terrain.platform_at=platform_at

    local function observed_park_edge(sign,wide,slope,speed)
        local source,target,x,destination,terrain_left,terrain_right
        if sign<0 then
            source={index=1,left=1433,right=wide and 1700 or 1523,open_left=true,open_right=true,
                segments=wide and {1433,1700,0,0}
                    or {1433,1447,0,0,1447,1523,0,slope or 0}}
            target={index=2,left=1343,right=1433,open_left=true,open_right=true,
                segments={1343,1433,-60,-60}}
            x,destination,terrain_left,terrain_right=1439,1427,1300,wide and 1750 or 1550
        else
            source={index=1,left=-1523,right=-1433,open_left=true,open_right=true,
                segments={-1523,-1447,0,0,-1447,-1433,0,0}}
            target={index=2,left=-1433,right=-1343,open_left=true,open_right=true,
                segments={-1433,-1343,-60,-60}}
            x,destination,terrain_left,terrain_right=-1439,-1427,-1550,-1300
        end
        local graph=assert(terrain.build({model=map10000.model,terrain_left=terrain_left,
            terrain_right=terrain_right,platforms={source,target},walls={},ropes={},
            candidates={walk={},step={},jumpup={1,2,x,destination,60},drop={},rope={}}}))
        local edge=assert(terrain.plan(graph,1,2,{speed=speed or 125,max_jump_height=77.00625}))[1]
        assert(edge.kind=="jumpup" and edge.directional_launch.sign==sign)
        return graph,edge
    end

    local function start_observed_approach(graph,edge)
        mover=move.new(graph);begin(edge)
        action,direction=nil,nil
        local start=edge.directional_launch.start_x
        world.character={x=start+edge.directional_launch.sign*30,y=0,on_ground=true}
        game.character={movement={max_speed=125,max_jump_height=77.00625},
            physics={x=world.character.x,velocity={x=0,y=0}}}
        ctx.tick.time=0
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach")
        return start
    end

    for _,sign in ipairs({-1,1}) do
        local graph,edge=observed_park_edge(sign)
        local start=start_observed_approach(graph,edge)
        assert(math.abs(start-(sign<0 and 1515 or -1515))<0.001
            and math.abs(edge.directional_launch.launch_x-(sign<0 and 1459.6747784061 or -1459.6747784061))<0.001
            and edge.directional_launch.min_speed==100,
            "the captured right edge and its mirror keep the native launch contract")
        local outward=-sign
        local release_x=start+sign*13.095
        world.character.x=release_x;game.character.physics.x=release_x
        game.character.physics.velocity.x=outward*125;ctx.tick.time=.1
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_settle"
            and direction==nil and action==nil and mover.runup_target==start,
            "measured outward speed releases before the four-pixel settle window")
        local drift={3.75,7.14,9.81,11.76,12.99,13.5,13.575}
        local speeds={125,101,77,53,29,5,0}
        for index,distance in ipairs(drift) do
            world.character.x=release_x+outward*distance
            game.character.physics.x=world.character.x
            game.character.physics.velocity.x=outward*speeds[index]
            ctx.tick.time=.1+index*.03
            assert(step(mover,ctx,world)=="running" and world.character.on_ground==true
                and (index==#drift and mover.phase=="directional_runup"
                    or index<#drift and mover.phase=="directional_settle")
                and action==nil,
                "the injected grounded native drift stays in settle until observed speed reaches zero")
        end
        assert(math.abs(world.character.x-start)<.5 and world.character.x>=mover.runup_left
            and world.character.x<=mover.runup_right,
            "the captured drift sample ends beside the original planned start")
        world.character.x=mover.runup_launch_x-sign*8
        game.character.physics.x=world.character.x
        game.character.physics.velocity.x=sign*99;ctx.tick.time=.36
        assert(step(mover,ctx,world)=="running" and action==nil
            and direction==mover.runup_direction and mover.runup_min_speed==100,
            "early settling must not lower the original minimum launch speed")
        game.character.physics.velocity.x=sign*100;ctx.tick.time=.37
        assert(step(mover,ctx,world)=="running" and action=="jump"
            and mover.phase=="launch" and world.character.on_ground==true,
            "the original grounded launch window remains the only jump gate")
        move.stop(mover)
    end

    local park_graph,park_edge=observed_park_edge(-1)
    local start=start_observed_approach(park_graph,park_edge)
    local early_x=start-13.095
    world.character.x=early_x;game.character.physics.x=early_x
    game.character.physics.velocity=nil;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach"
        and direction=="right" and action==nil,
        "unknown velocity keeps the ordinary approach gate")
    move.stop(mover)

    start=start_observed_approach(park_graph,park_edge)
    early_x=start-13.095
    world.character.x=early_x;game.character.physics.x=early_x
    game.character.physics.velocity.x=-125;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach"
        and direction=="right" and action==nil,
        "velocity toward the launch point is not outward braking evidence")
    move.stop(mover)

    start=start_observed_approach(park_graph,park_edge)
    world.character.x=start+6;game.character.physics.x=world.character.x
    game.character.physics.velocity.x=125;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach"
        and direction=="left" and action==nil,
        "after crossing the start toward the lip, the mover corrects inward instead of settling")
    move.stop(mover)

    start=start_observed_approach(park_graph,park_edge)
    early_x=start-13.095
    world.character.x=early_x;game.character.physics.x=early_x
    game.character.physics.velocity.x=126;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach"
        and direction=="right" and action==nil,
        "speed beyond the planner model is not trusted as ordinary braking evidence")
    move.stop(mover)

    local fast_graph,fast_edge=observed_park_edge(-1,false,nil,150)
    start=start_observed_approach(fast_graph,fast_edge)
    early_x=start-13.095
    world.character.x=early_x;game.character.physics.x=early_x
    game.character.physics.velocity.x=125;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach"
        and direction=="right" and action==nil,
        "a planner model above the observed ordinary speed range keeps the original approach gate")
    move.stop(mover)

    local slope_graph,slope_edge=observed_park_edge(-1,false,1)
    start=start_observed_approach(slope_graph,slope_edge)
    early_x=start-13.095
    world.character.x=early_x;game.character.physics.x=early_x
    game.character.physics.velocity.x=125;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach"
        and direction=="right" and action==nil,
        "the early window is limited to flat connected source segments")
    move.stop(mover)

    local short_graph=assert(terrain.build({model=map10000.model,terrain_left=1300,terrain_right=1520,
        platforms={
            {index=1,left=1433,right=1493,open_left=true,open_right=true,segments={1433,1493,0,0}},
            {index=2,left=1343,right=1433,open_left=true,open_right=true,segments={1343,1433,-60,-60}},
        },walls={},ropes={},candidates={walk={},step={},jumpup={1,2,1439,1427,60},drop={},rope={}}}))
    local short_edge=assert(terrain.plan(short_graph,1,2,{speed=125,max_jump_height=77.00625}))[1]
    assert(short_edge.directional_launch.runup_distance<44)
    start=start_observed_approach(short_graph,short_edge)
    early_x=start-13
    world.character.x=early_x;game.character.physics.x=early_x
    game.character.physics.velocity.x=125;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach"
        and direction=="right" and action==nil,
        "early release cannot consume the planner's minimum legal runway")
    move.stop(mover)

    local wide_graph,wide_edge=observed_park_edge(-1,true)
    start=start_observed_approach(wide_graph,wide_edge)
    early_x=start-13.095
    world.character.x=early_x;game.character.physics.x=early_x
    game.character.physics.velocity.x=125;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach"
        and direction=="right" and action==nil,
        "a normal wide platform retains the four-pixel approach window")
    move.stop(mover)

    start=start_observed_approach(park_graph,park_edge)
    early_x=start-13.095
    world.character={x=early_x,y=0,on_ground=false}
    game.character.physics.x=early_x;game.character.physics.velocity.x=125;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach"
        and direction==nil and action==nil,
        "airborne projection over the source waits without claiming a brake")
    world.character.on_ground=true;ctx.tick.time=.2
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_settle"
        and direction==nil and action==nil,
        "a real landing on the same source may then use measured outward braking")
    move.stop(mover)

    start=start_observed_approach(park_graph,park_edge)
    early_x=start-13.095
    world.character.x=early_x;game.character.physics.x=early_x
    game.character.physics.velocity.x=125;ctx.tick.time=.1
    assert(step(mover,ctx,world)=="running" and mover.phase=="directional_settle")
    world.character={x=start,y=0,on_ground=false}
    game.character.physics.x=start;game.character.physics.velocity.x=0;ctx.tick.time=.2
    local grounded_status,grounded_reason=step(mover,ctx,world)
    assert(grounded_status=="failed" and grounded_reason=="runup_unavailable"
        and mover.last_failure.detail=="runup_airborne" and action==nil and direction==nil,
        "settling speed alone cannot replace a real grounded source")

    start=start_observed_approach(park_graph,park_edge)
    world.character={x=mover.runup_right+1,y=0,on_ground=false}
    game.character.physics.x=world.character.x;game.character.physics.velocity.x=125;ctx.tick.time=.1
    local void_status,void_reason=step(mover,ctx,world)
    assert(void_status=="failed" and void_reason=="runup_unavailable"
        and mover.last_failure.detail=="runup_airborne" and action==nil and direction==nil,
        "airborne outside the original corridor still fails closed without Jump")

    terrain.platform_at=directional_platform_stub
end

-- #724: the stock Perion slopes need the same early neutral as #654, but only
-- while a current native update maps the real support and both x projections
-- are inside the unchanged signed (4,14] window. Stopping still has to prove
-- the same support and at least 30px of real runway before the original launch.
do
    local saved_platform_at,saved_map,saved_generation,saved_scene,saved_jump=
        terrain.platform_at,world.map_id,world.scene_generation,ctx.scene,game.player.jump
    terrain.platform_at=platform_at
    local navigation=dofile("bot/test/fixtures/map_102000000.lua").navigation
    local graph=assert(terrain.build(navigation))
    graph.foothold_platform[482],graph.foothold_platform[393]=123,27
    local p120=assert(terrain.plan(graph,123,114,{speed=125,max_jump_height=77.00625})[1])
    local p28=assert(terrain.plan(graph,27,17,{speed=125,max_jump_height=77.00625})[1])
    assert(p120.kind=="horizontal_jump" and p120.provenance=="derived_horizontal"
        and p120.directional_launch.start_x==2654 and p120.directional_launch.launch_x==2597
        and p120.rise>0 and p28.kind=="horizontal_jump" and p28.provenance=="derived_horizontal"
        and p28.directional_launch.start_x==2233 and p28.directional_launch.launch_x==2169
        and p28.rise>0,"the two captured Perion edges keep their stock positive-rise contracts")
    local updates,jumps=1700,0
    game.player.jump=function(value)
        if value==false then action=nil;return true end
        action="jump";jumps=jumps+1;return true
    end
    local function sample(edge,support,display_x,native_x,y,speed,time,ground)
        updates=updates+1
        ground=ground~=false
        world.character={x=display_x,y=y,on_ground=ground,on_rope=false}
        game.character={x=display_x,y=y,on_ground=ground,on_rope=false,native_updates=updates,
            movement={max_speed=125,max_jump_height=77.00625},physics={x=native_x,y=y,on_ground=ground,
                update_id=updates,support_foothold_id=support,velocity={x=speed,y=0}}}
        ctx.tick.time=time
        return step(mover,ctx,world)
    end
    local function prepare(edge,support,y)
        mover=move.new(graph);begin(edge);direction,action=nil,nil
        world.map_id,world.scene_generation=102000000,9
        ctx.scene={map_id=102000000,scene_generation=9,terrain={navigation=navigation}}
        local start=edge.directional_launch.start_x
        assert(sample(edge,support,start+edge.directional_launch.sign*25,start+edge.directional_launch.sign*25,
            y,0,0)=="running" and mover.phase=="directional_approach")
    end
    local function early(edge,support,display_x,native_x,y,speed)
        local before=jumps
        assert(sample(edge,support,display_x,native_x,y,speed,.1)=="running"
            and mover.phase=="directional_settle" and direction==nil and action==nil and jumps==before,
            "a captured same-update slope window may only release movement early")
    end

    prepare(p120,482,411.5)
    early(p120,482,2641,2641.4995314011385,411.5,124.98827337114545)
    assert(sample(p120,482,2641,2641.4995314011385,411.5,0,.13)=="running"
        and mover.phase=="directional_runup" and jumps==0,
        "P120 may enter the old runup only after a grounded same-support stop with 44px left")
    assert(sample(p120,482,2605,2605,411.5,-99,.2)=="running"
        and mover.phase=="directional_runup" and action==nil)
    assert(sample(p120,482,2605,2605,411.5,-100,.23)=="running"
        and mover.phase=="flight" and action=="jump" and jumps==1,
        "early neutral does not lower the original speed or launch-window gate")
    move.stop(mover)

    prepare(p28,393,-44.75)
    early(p28,393,2222,2222.5729628177824,-44.75,128.40121325452924)
    assert(sample(p28,393,2222,2222.5729628177824,-44.75,0,.13)=="running"
        and mover.phase=="directional_runup" and jumps==1,
        "P28 accepts the captured 128.4 outward slope sample without inventing a speed threshold")
    move.stop(mover)

    local mirror_navigation={}
    local mirror={navigation=mirror_navigation,model={drop_max=65},foothold_platform={[482]=1},platforms={
        {left=-2662,right=-2589,open_left=true,open_right=true,segments={-2662,-2589,411,412}},
        {left=-2580,right=-2520,open_left=true,open_right=true,segments={-2580,-2520,337,337}},
    }}
    local mirror_edge={kind="horizontal_jump",provenance="derived_horizontal",from=1,to=2,x=-2597,
        destination=-2564,rise=74,directional_launch={mode="horizontal_jump",sign=1,direction="right",
            model_speed=125,model_jump_height=77,source={platform=1,x=-2597,
                y=411+65/73,left=-2662,right=-2589},target={platform=2,node=2,x=-2564,y=337,
                left=-2580,right=-2520},launch_x=-2597,start_x=-2654,corridor_left=-2662,
            corridor_right=-2589,available_distance=65,runup_distance=57,min_speed=100,
            window_before=8,window_after=4}}
    graph=mirror;navigation=mirror_navigation
    prepare(mirror_edge,482,411.5)
    early(mirror_edge,482,-2641,-2641.4995314011385,411.5,-124.98827337114545)
    move.stop(mover)

    graph=assert(terrain.build(dofile("bot/test/fixtures/map_102000000.lua").navigation))
    navigation=graph.navigation;graph.foothold_platform[482],graph.foothold_platform[393]=123,27
    p120=assert(terrain.plan(graph,123,114,{speed=125,max_jump_height=77.00625})[1])
    for _,weak in ipairs({
        {2641,2641.5,nil,"right","missing support"},
        {2639,2641.5,482,"right","display before window"},
        {2641,2651,482,"right","native past window"},
    }) do
        prepare(p120,482,411.5)
        assert(sample(p120,weak[3],weak[1],weak[2],411.5,125,.1)=="running"
            and mover.phase=="directional_approach" and direction==weak[4] and action==nil,
            weak[5].." keeps the old approach outside strong dual-coordinate proof")
        move.stop(mover)
    end
    local original_segments=graph.platforms[123].segments
    prepare(p120,482,411.5)
    graph.platforms[123].segments={2589,2645,412,412-56/73,2646,2662,412-57/73,411}
    assert(sample(p120,482,2641,2641.5,411.5,125,.1)=="running"
        and mover.phase=="directional_approach" and direction=="right" and action==nil,
        "a gap before the open lip cannot borrow the slope neutral")
    graph.platforms[123].segments=original_segments;move.stop(mover)
    graph.platforms[123].open_right=false
    prepare(p120,482,411.5)
    assert(sample(p120,482,2641,2641.5,411.5,125,.1)=="running"
        and mover.phase=="directional_approach" and direction=="right" and action==nil,
        "a closed or vertically blocked outer lip cannot borrow the slope neutral")
    graph.platforms[123].open_right=true;move.stop(mover)

    local original_launch=p120.directional_launch.launch_x
    p120.directional_launch.launch_x=p120.directional_launch.start_x-43
    prepare(p120,482,411.5)
    assert(sample(p120,482,2641,2641.5,411.5,125,.1)=="running"
        and mover.phase=="directional_approach" and direction=="right" and action==nil,
        "the unchanged 14px window cannot consume a contract with under 30px runway")
    p120.directional_launch.launch_x=original_launch;move.stop(mover)
    local original_rise=p120.rise
    p120.rise=-(graph.model.drop_max+1)
    prepare(p120,482,411.5)
    assert(sample(p120,482,2641,2641.5,411.5,125,.1)=="running"
        and mover.phase=="directional_approach" and direction=="right" and action==nil,
        "a deep derived fall cannot enter the native slope brake")
    p120.rise=original_rise;move.stop(mover)

    local failures={
        {"native observation loss",nil,2641,2641.5,411.5,0,true,"source_mismatch"},
        {"source corridor exit",482,2663,2663,411.5,0,true,"runup_outside_source"},
        {"airborne while settling",482,2641,2641.5,411.5,0,false,"runup_airborne"},
        {"wrong support while settling",393,2641,2641.5,411.5,0,true,"source_mismatch"},
        {"stopped with short actual runway",482,2626,2626,411.5,0,true,"runup_too_short"},
    }
    for _,case in ipairs(failures) do
        prepare(p120,482,411.5);early(p120,482,2641,2641.5,411.5,125)
        local status,reason=sample(p120,case[2],case[3],case[4],case[5],case[6],.13,case[7])
        assert(status=="failed" and reason=="runup_unavailable" and mover.last_failure.detail==case[8]
            and mover.retries==0 and action==nil and jumps==1,case[1].." fails once without Jump")
    end
    prepare(p120,482,411.5);early(p120,482,2641,2641.5,411.5,125)
    assert(sample(p120,482,2641,2641.5,411.5,nil,.13)=="running"
        and mover.phase=="directional_settle" and action==nil,
        "strict slope settle cannot infer rest from repeated display x without native velocity")
    local status,reason=sample(p120,482,2641,2641.5,411.5,nil,.61)
    assert(status=="failed" and reason=="runup_unavailable" and mover.last_failure.detail=="settle_timeout"
        and mover.retries==0 and action==nil and jumps==1,
        "missing native settle velocity remains bounded without Jump")
    prepare(p120,482,411.5);early(p120,482,2641,2641.5,411.5,125)
    status,reason=sample(p120,482,2642,2642.5,411.5,20,.61)
    assert(status=="failed" and reason=="runup_unavailable" and mover.last_failure.detail=="settle_timeout"
        and mover.retries==0 and action==nil and jumps==1,
        "unknown slope braking that never stops remains bounded by the old settle deadline")

    terrain.platform_at,world.map_id,world.scene_generation,ctx.scene,game.player.jump=
        saved_platform_at,saved_map,saved_generation,saved_scene,saved_jump
end

-- #633: plan from the original in02 landing, not its post-failure P16 landing.
-- Use the #654 neutral brake distance with a delayed tick schedule to exercise
-- the original P4 lip failure deterministically; this is not a temple frame capture.
do
    local saved_platform_at=terrain.platform_at
    terrain.platform_at=platform_at
    local graph=assert(terrain.build(dofile("bot/test/fixtures/map_102000003.lua").navigation))
    local stands={}
    for index in pairs(terrain.approach_points(graph,-295,20,200,12)) do stands[index]=true end
    local source=assert(platform_at(graph,248,122,20))
    local edges=assert(terrain.plan(graph,source,nil,{target_platforms=stands,drop_policy="conservative",
        speed=125,max_jump_height=77.00625}))
    local edge=edges[1]
    local launch=edge.directional_launch
    assert(source==4 and edge.kind=="horizontal_jump" and edge.to==15 and edge.rise==-9
        and launch.corridor_left==206 and launch.corridor_right==287 and launch.start_x==279
        and launch.launch_x==214 and launch.min_speed==100 and launch.direction=="left"
        and edge.provenance=="derived_horizontal" and edges[2].to==1,
        "the stock planner must select the historical first edge without changing its launch contract")

    local function prepare_temple_jump()
        mover=move.new(graph);begin(edge)
        action,direction=nil,nil
        world.character={x=248,y=122,on_ground=true}
        game.character={movement={max_speed=125,max_jump_height=77.00625},physics={x=248,velocity={x=0,y=0}}}
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach")
    end
    local function observe_temple_x(x,vx,t)
        world.character={x=x,y=122,on_ground=x<=287}
        game.character.physics.x=x
        game.character.physics.velocity.x=vx
        ctx.tick.time=t
        return step(mover,ctx,world)
    end

    prepare_temple_jump()
    local stopped_intent_at,t
    for i=0,3 do
        local x=267.155+i*3.75
        t=.1+i*.03
        assert(observe_temple_x(x,125,t)=="running" and action==nil)
        if direction==nil then stopped_intent_at=x;break end
        assert(direction=="right")
    end
    assert(stopped_intent_at,"the test input must eventually release right")
    local drift,speeds={3.75,7.14,9.81,11.76,12.99,13.5,13.575},{125,101,77,53,29,5,0}
    for i,dx in ipairs(drift) do
        local result,failure=observe_temple_x(stopped_intent_at+dx,speeds[i],t+i*.03)
        assert(result=="running" and action==nil and direction==nil and world.character.on_ground,
            "#633: late release slides off P4 before the first jump: "..tostring(failure))
    end
    assert(stopped_intent_at==267.155 and mover.phase=="directional_runup"
        and mover.runup_target==279 and mover.runup_launch_x==214)
    assert(observe_temple_x(223,-125,.35)=="running" and action==nil and direction=="left",
        "even full speed must not jump outside the original window")
    assert(observe_temple_x(222,-99,.38)=="running" and action==nil and direction=="left",
        "braking earlier must not lower the original minimum launch speed")
    assert(observe_temple_x(222,-100,.41)=="running" and action=="jump" and mover.phase=="flight",
        "first attempt may submit Jump only after settling and meeting the original launch gates")
    world.character={x=189,y=96,on_ground=false}
    game.character.physics.x,ctx.tick.time=189,.65
    assert(step(mover,ctx,world)=="running" and mover.index==1,
        "airborne motion does not complete the original edge")
    world.character={x=169,y=131,on_ground=true}
    game.character.physics.x,ctx.tick.time=169,.95
    assert(step(mover,ctx,world)=="done" and action==nil and direction==nil,
        "the real target platform is still required to end the scripted jump")

    for _,vx in ipairs({false,-125,126}) do
        prepare_temple_jump()
        assert(observe_temple_x(267.155,vx or nil,.1)=="running" and direction=="right" and action==nil,
            "unknown, inward and out-of-model horizontal speeds keep the original approach gate")
        move.stop(mover)
    end
    local platform=graph.platforms[edge.from]
    platform.open_right=false
    prepare_temple_jump()
    assert(observe_temple_x(267.155,125,.1)=="running" and direction=="right" and action==nil,
        "the horizontal brake needs a proven open lip on the outward approach side")
    move.stop(mover)
    platform.open_right=true
    edge.provenance="unproven"
    prepare_temple_jump()
    assert(observe_temple_x(267.155,125,.1)=="running" and direction=="right" and action==nil,
        "the horizontal brake only applies to the derived gap-jump class")
    move.stop(mover)
    terrain.platform_at=saved_platform_at
end

local function runup(sign, distance, max_speed)
    game.character = max_speed and {movement={max_speed=max_speed}} or nil
    local graph,edge=planned_jumpup(sign,distance,max_speed or 50)
    mover = move.new(graph)
    begin(edge)
    world.character={x=0,y=0,on_ground=true}
    action, direction = nil, nil
    assert(step(mover,ctx,world)=="running" and action==nil)
    assert(mover.runup_target == -sign*distance, "select the longest safe runup candidate")
    assert(step(mover,ctx,world)=="running" and direction==(sign==1 and "left" or "right") and action==nil)
    world.character.x=-sign*distance; ctx.tick.time=0.5
    assert(step(mover,ctx,world)=="running" and direction==nil and action==nil)
    game.character = {physics={velocity={x=0}}}
    ctx.tick.time=0.51
    assert(step(mover,ctx,world)=="running" and direction==nil and action==nil)
    ctx.tick.time=0.52
    assert(step(mover,ctx,world)=="running" and direction==(sign==1 and "right" or "left") and action==nil)
    game.character.physics.velocity = nil -- exercise the sampled-position fallback
end
for _, sign in ipairs({1,-1}) do
    for _, distance in ipairs({100,80,32,20,12}) do
        runup(sign,distance)
        -- A large displacement outside the launch window is insufficient.
        if distance == 32 then
            world.character.x=-sign*20; ctx.tick.time=0.6
            assert(step(mover,ctx,world)=="running" and action==nil)
        end
        -- No elapsed time and zero speed cannot trigger a jump.
        assert(step(mover,ctx,world)=="running" and action==nil)
        world.character.x=-sign*8; ctx.tick.time=distance == 32 and 0.7 or 0.55
        assert(step(mover,ctx,world)=="running" and action=="jump")
        world.character.on_ground=false; world.character.y=-11; ctx.tick.time=0.8
        assert(step(mover,ctx,world)=="running")
        world.character.on_ground=true; world.character.x=sign*40
        assert(step(mover,ctx,world)=="done")
    end
end
-- Entering the launch window below 40px/s does not jump; exactly 40 does.
runup(1,20)
world.character.x=-12; ctx.tick.time=1
assert(step(mover,ctx,world)=="running" and action==nil)
world.character.x=-7; ctx.tick.time=1.125
assert(step(mover,ctx,world)=="running" and action=="jump")
move.stop(mover)
-- With a known maximum speed, reaching the old 40px/s threshold is not enough.
runup(1,20,125)
world.character.x=-8; ctx.tick.time=0.72 -- 60px/s, below 80% of 125
assert(step(mover,ctx,world)=="running" and action==nil,
    "do not launch below 80% of the known maximum speed")
world.character.x=-2; ctx.tick.time=0.77 -- 120px/s
assert(step(mover,ctx,world)=="running" and action=="jump",
    "launch once the measured speed exceeds 80% of maximum")
move.stop(mover)
-- A slow short runup fails once with structured diagnostics; travel owns replanning.
runup(1,12,125)
game.character.movement = {max_speed=125}
world.character.x=-8; ctx.tick.time=ctx.tick.time+0.2
assert(step(mover,ctx,world)=="running" and action==nil)
world.character.x=13; ctx.tick.time=ctx.tick.time+0.5
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="runup_unavailable" and action==nil
    and mover.last_failure.detail=="launch_overshoot" and mover.last_failure.attempts==1,
    "insufficient speed must fail without repeating the same edge")
-- A long runup at low max_speed needs more than the old fixed 1.5 seconds.
runup(1,100,40)
assert(mover.runup_model_speed==40 and mover.runup_duration==7,
    "runup deadlines must use the planner contract model speed")
for i=1,8 do
    world.character.x=-100+i*10; ctx.tick.time=0.52+i*0.3
    assert(step(mover,ctx,world)=="running" and action==nil and mover.retries==0,
        "distance-scaled runup timeout must allow a slow long approach")
end
world.character.x=-8; ctx.tick.time=3.22
assert(step(mover,ctx,world)=="running" and action=="jump",
    "a long runup can launch after the former fixed timeout")
move.stop(mover)
-- Use actual geometry for airborne projection and approach recovery.
local directional_platform_stub = terrain.platform_at
terrain.platform_at = platform_at
local airborne_graph,airborne_edge=planned_jumpup(1,80,125)
mover=move.new(airborne_graph)
begin(airborne_edge)
world.character={x=-50,y=-5,on_ground=false}
game.character={physics={velocity={x=0,y=210}},movement={max_speed=125}}
action,direction=nil,nil
assert(step(mover,ctx,world)=="running" and mover.phase=="directional_prepare" and direction==nil and action==nil,
    "airborne start must wait instead of failing")
ctx.tick.time=0.1; world.character.y=0; world.character.on_ground=true
assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach")
assert(step(mover,ctx,world)=="running" and direction=="left")
world.character={x=-55,y=-8,on_ground=false}; ctx.tick.time=0.13
assert(step(mover,ctx,world)=="running" and direction==nil and action==nil,
    "knockback over the runup source interrupts approach without starting the jump")
world.character={x=-55,y=0,on_ground=true}; ctx.tick.time=0.17
assert(step(mover,ctx,world)=="running" and direction=="left" and action==nil,
    "landing on the source resumes approach")
world.character.x=-80; ctx.tick.time=0.2
assert(step(mover,ctx,world)=="running" and mover.phase=="directional_settle")
ctx.tick.time=0.23; assert(step(mover,ctx,world)=="running" and mover.phase=="directional_runup")
ctx.tick.time=0.3; world.character.x=-8; game.character.physics.velocity.x=125
assert(step(mover,ctx,world)=="running" and action=="jump", "runup launches after landing")
ctx.tick.time=0.32
assert(step(mover,ctx,world)=="running" and action=="jump" and mover.phase=="launch",
    "an earlier airborne sample must not count as the new jump leaving the ground")
move.stop(mover)
mover=move.new(airborne_graph)
begin(airborne_edge)
world.character={x=-50,y=0,on_ground=true}
assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach")
world.character={x=mover.runup_left-1,y=-8,on_ground=false}; ctx.tick.time=0.1
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="runup_unavailable" and direction==nil and action==nil,
    "airborne outside the planned approach corridor still fails and releases input")
-- An actor that never lands remains bounded by the existing edge deadline.
mover=move.new(airborne_graph)
begin(airborne_edge)
world.character={x=-50,y=-5,on_ground=false}; game.character={physics={velocity={x=1,y=210}}}
assert(step(mover,ctx,world)=="running")
ctx.tick.time=20
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="timeout" and mover.last_failure.velocity_y==210)
-- R51 Perion weapon-shop trace: u563 is stationary; at u577 both
-- coordinate projections pick the neighbour even while the client reports FH83.
do
    local saved_map, saved_generation, saved_scene = world.map_id, world.scene_generation, ctx.scene
    local navigation = dofile("bot/test/fixtures/map_102000000.lua").navigation
    local source, wrong = 75, 108 -- same strips, different fixture numbering than the live map
    navigation.platforms[source].foothold_ids = {83,108,113}
    navigation.platforms[wrong].foothold_ids = {84}
    local graph = assert(terrain.build(navigation))
    world.map_id, world.scene_generation = 102000000, 4
    local scene = {map_id=world.map_id,scene_generation=4,terrain={navigation=navigation}}
    local target = terrain.platform_at(graph, 1716, 668.82417582418, 20)
    assert(terrain.platform_at(graph,734,596,20) == wrong and terrain.platform_at(graph,780,595,20) == wrong
        and terrain.platform_at(graph,781,595,20) == wrong and terrain.platform_at(graph,780,594,20) == source)
    local path = assert(terrain.plan(graph, source, target,
        {speed=125,max_jump_height=77.00625,drop_policy="conservative"}))
    assert(#path == 1 and path[1].kind == "horizontal_jump" and path[1].from == source)
    local function sample(update, x, y, native_x, native_y, foothold, speed)
        world.character = {x=x,y=y,on_ground=true,on_rope=false}
        game.character = {x=x,y=y,on_ground=true,on_rope=false,native_updates=update,
            physics={x=native_x,y=native_y,on_ground=true,update_id=update,support_foothold_id=foothold,velocity={x=speed,y=0}}}
    end
    local function prepare_sample()
        mover = move.new(graph)
        begin(path[1])
        ctx.scene = scene
        sample(563,734,596,733.9762414001207,595.692829859338,83,0)
        direction, action = nil, nil
    end
    prepare_sample()
    assert(step(mover,ctx,world) == "running" and mover.phase == "directional_approach"
        and direction == nil and action == nil, "the current support ID must confirm the planned jump source")
    sample(577,780,595,781,595,83,125)
    ctx.tick.time = 0.42
    assert(step(mover,ctx,world) == "running" and direction == "right" and action == nil,
        "u577 remains on FH83 even though both coordinates pick the neighbouring platform")
    sample(591,834,594,834.3,594,108,125)
    ctx.tick.time = 0.84
    assert(step(mover,ctx,world) == "running" and direction == "right" and action == nil,
        "crossing to another support ID on the same platform preserves the planned edge")
    sample(592,780,595,781,595,83,125)
    game.character.physics.update_id = 591
    status, reason = step(mover,ctx,world)
    assert(status == "failed" and reason == "runup_unavailable" and mover.last_failure.detail == "source_mismatch"
        and direction == nil and action == nil, "the grounded approach cannot reuse a stale support ID")

    for _, weaken in ipairs({
        function(actor) actor.physics = nil end,
        function(actor) actor.physics.update_id = 562 end,
        function(actor) actor.physics.on_ground = false end,
        function(actor) actor.on_ground = nil end,
        function(actor) actor.x = 733 end,
        function(actor) actor.on_rope = true end,
        function(actor) actor.physics.support_foothold_id = nil end,
        function(actor) actor.physics.support_foothold_id = 0 end,
        function(actor) actor.physics.support_foothold_id = "83" end,
        function(actor) actor.physics.support_foothold_id = 999 end,
        function(actor) actor.physics.support_foothold_id = 84 end,
        function() ctx.scene = {map_id=world.map_id,scene_generation=4,terrain={navigation={}}} end,
        function() ctx.scene = {map_id=world.map_id,scene_generation=5,terrain={navigation=navigation}} end,
        function() ctx.scene = {map_id=102000001,scene_generation=4,terrain={navigation=navigation}} end,
    }) do
        prepare_sample()
        weaken(game.character)
        status, reason = step(mover,ctx,world)
        assert(status == "failed" and reason == "runup_unavailable" and mover.last_failure.detail == "source_mismatch"
            and direction == nil and action == nil, "missing, stale, invalid or wrong support must not override the display")
    end
    for _, foothold in ipairs({false,84}) do
        prepare_sample()
        sample(577,780,594,781,595,foothold or nil,125)
        status, reason = step(mover,ctx,world)
        if foothold then
            assert(status == "failed" and reason == "runup_unavailable" and mover.last_failure.detail == "source_mismatch",
                "known wrong support rejects even a matching display projection")
        else
            assert(status == "running" and mover.phase == "directional_approach",
                "old observations without a support ID retain successful display validation")
        end
        assert(direction == nil and action == nil)
    end
    for _, foothold in ipairs({83,84}) do
        prepare_sample()
        sample(577,780,594,nil,nil,foothold,125)
        status, reason = step(mover,ctx,world)
        if foothold == 83 then
            assert(status == "running" and mover.phase == "directional_approach",
                "without native x a matching display may still use the original source check")
        else
            assert(status == "failed" and reason == "runup_unavailable" and mover.last_failure.detail == "source_mismatch",
                "a known wrong source always rejects, even when the native coordinate is unavailable")
        end
        assert(direction == nil and action == nil)
    end
    prepare_sample()
    world.character.on_ground = false
    assert(step(mover,ctx,world) == "running" and mover.phase == "directional_prepare"
        and direction == nil and action == nil, "a support ID must not override observed airborne state")
    move.stop(mover)

    -- Same support, but its observed x is outside a narrower lawful corridor.
    path[1].directional_launch.corridor_left = 730
    for _, established in ipairs({false,true}) do
        prepare_sample()
        if established then assert(step(mover,ctx,world) == "running" and mover.phase == "directional_approach") end
        game.character.physics.x = 729
        status, reason = step(mover,ctx,world)
        assert(status == "failed" and reason == "runup_unavailable" and mover.last_failure.detail == "runup_outside_source"
            and direction == nil and action == nil, "a native point outside the planned corridor must not permit movement")
    end
    world.map_id, world.scene_generation, ctx.scene = saved_map, saved_generation, saved_scene
end

-- Both coordinates can be inside the source corridor while only the display
-- footpoint is in the launch window. A verified support needs both in range.
do
    local saved_map, saved_generation, saved_scene = world.map_id, world.scene_generation, ctx.scene
    local navigation = {}
    world.map_id, world.scene_generation = 1, 4
    ctx.scene = {map_id=1,scene_generation=4,terrain={navigation=navigation}}
    local graph = {navigation=navigation,foothold_platform={[83]=1},platforms={
        {left=0,right=120,segments={0,120,0.1,0.1}},
        {left=145,right=200,segments={145,200,0.1,0.1}},
        {left=0,right=120,segments={0,120,0,0}},
    }}
    local edge = {kind="horizontal_jump",from=1,to=2,x=112,destination=155,rise=0,
        directional_launch={mode="horizontal_jump",sign=1,direction="right",model_speed=125,model_jump_height=77,
            source={platform=1,x=112,y=0.1,left=0,right=120},
            target={platform=2,node=2,x=155,y=0.1,left=145,right=200},
            launch_x=112,start_x=20,corridor_left=0,corridor_right=120,available_distance=112,runup_distance=92,
            min_speed=100,window_before=8,window_after=4}}
    local function sample(time, x, native_x, speed)
        local update = ctx.tick.index + 1
        world.character = {x=x,y=0,on_ground=true}
        game.character = {x=x,y=0,on_ground=true,native_updates=update,
            physics={x=native_x,y=0.1,on_ground=true,update_id=update,support_foothold_id=83,velocity={x=speed,y=0}}}
        ctx.tick.time = time
        return step(mover,ctx,world)
    end
    local function prepare_runup()
        mover = move.new(graph)
        begin(edge)
        direction, action = nil, nil
        assert(sample(0,20,20.65,0) == "running" and mover.phase == "directional_approach")
        assert(sample(0.03,20,20.65,0) == "running" and mover.phase == "directional_settle")
        assert(sample(0.06,20,20.65,0) == "running" and mover.phase == "directional_runup")
    end
    prepare_runup()
    assert(sample(0.7,104,103.25,100) == "running" and mover.phase == "directional_runup"
        and direction == "right" and action == nil, "native before the window must keep running without Jump")
    assert(sample(0.73,105,104,100) == "running" and mover.phase == "flight" and action == "jump",
        "submit Jump once both coordinates enter the original window")
    move.stop(mover)

    prepare_runup()
    assert(sample(0.82,116,115.95,99) == "running" and mover.phase == "directional_runup" and action == nil)
    status, reason = sample(0.85,116,116.65,100)
    assert(status == "failed" and reason == "runup_unavailable" and mover.last_failure.detail == "launch_overshoot"
        and mover.runup_window_after_effective == 4 and direction == nil and action == nil,
        "native past the window must release input even if the display is still in range")

    prepare_runup()
    assert(sample(0.82,116,115.95,99) == "running" and mover.phase == "directional_runup" and action == nil)
    status, reason = sample(0.85,116,nil,100)
    assert(status == "failed" and reason == "runup_unavailable" and mover.last_failure.detail == "source_mismatch"
        and direction == nil and action == nil, "a matching ID cannot override a wrong display if native x is missing")
    world.map_id, world.scene_generation, ctx.scene = saved_map, saved_generation, saved_scene
end
terrain.platform_at = directional_platform_stub
-- A directional edge without a planner contract fails once and releases input.
mover=move.new({platforms={{left=-100,right=100,segments={-100,100,0,0}}}})
begin({kind="jumpup",from=1,to=2,x=0,destination=40});action=nil;direction=nil
world.character={x=0,y=0,on_ground=true}
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="runup_unavailable" and direction==nil and action==nil)
assert(mover.last_failure.detail=="launch_contract_invalid" and mover.last_failure.phase=="directional_prepare"
    and mover.last_failure.launch_contract_source=="missing" and mover.last_failure.attempts==1,
    "missing planner contracts fail structurally without mover geometry fallback")
local invalid_graph,valid_contract_edge=planned_jumpup(1,32,125)
local function copy_contract_edge()
    local edge={}
    for key,value in pairs(valid_contract_edge) do edge[key]=value end
    edge.directional_launch={}
    for key,value in pairs(valid_contract_edge.directional_launch) do edge.directional_launch[key]=value end
    edge.directional_launch.source={}
    for key,value in pairs(valid_contract_edge.directional_launch.source) do edge.directional_launch.source[key]=value end
    edge.directional_launch.target={}
    for key,value in pairs(valid_contract_edge.directional_launch.target) do edge.directional_launch.target[key]=value end
    return edge
end
for _,mutate in ipairs({
    function(contract) contract.mode="horizontal_jump" end,
    function(contract) contract.source.platform=2 end,
    function(contract) contract.target.node=1 end,
    function(contract) contract.sign=-1 end,
    function(contract) contract.direction="left" end,
    function(contract) contract.model_jump_height=nil end,
    function(contract) contract.model_jump_height=0/0 end,
    function(contract) contract.model_jump_height=0 end,
    function(contract) contract.min_speed=0 end,
}) do
    local edge=copy_contract_edge();mutate(edge.directional_launch)
    mover=move.new(invalid_graph);begin(edge)
    world.character={x=0,y=0,on_ground=true};ctx.tick.time=0;action=nil;direction="right"
    status,reason=step(mover,ctx,world)
    assert(status=="failed" and reason=="runup_unavailable" and direction==nil and action==nil
        and mover.last_failure.detail=="launch_contract_invalid"
        and mover.last_failure.launch_contract_source=="invalid"
        and mover.last_failure.attempts==1,
        "inconsistent launch identity must fail before approach")
end
-- Revalidate identity at launch so a stale/mutated edge cannot submit Jump.
local launch_invalid_edge=copy_contract_edge()
mover=move.new(invalid_graph);begin(launch_invalid_edge)
world.character={x=0,y=0,on_ground=true};ctx.tick.time=0;action=nil
assert(step(mover,ctx,world)=="running")
world.character.x=mover.runup_target;ctx.tick.time=.1
assert(step(mover,ctx,world)=="running")
game.character={physics={velocity={x=0}}};ctx.tick.time=.2
assert(step(mover,ctx,world)=="running" and mover.phase=="directional_runup")
launch_invalid_edge.directional_launch.direction="left"
world.character.x=mover.runup_launch_x-8;game.character.physics.velocity.x=125;ctx.tick.time=.3
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="runup_unavailable" and action==nil and direction==nil
    and mover.last_failure.detail=="launch_contract_invalid"
    and mover.last_failure.launch_contract_source=="invalid"
    and mover.last_failure.attempts==1,
    "launch identity must be revalidated immediately before Jump")
-- A stalled directional approach is terminal for this edge and releases input.
local stalled_graph,stalled_edge=planned_jumpup(1,100,50)
mover=move.new(stalled_graph)
begin(stalled_edge);action=nil;direction=nil
world.character={x=0,y=0,on_ground=true}
assert(step(mover,ctx,world)=="running" and mover.phase=="directional_approach")
ctx.tick.time=7
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="runup_unavailable" and direction==nil and action==nil
    and mover.last_failure.detail=="approach_timeout" and mover.last_failure.attempts==1)
-- Regression: approach a leftward jump from far across the same wide platform.
-- Walking toward the run-up point must not be mistaken for retreat or a retry.
local wide_graph=assert(terrain.build({model=map10000.model,terrain_left=880,terrain_right=3458,
    platforms={
        {index=1,left=938,right=3458,open_left=true,open_right=true,segments={938,3458,0,0}},
        {index=2,left=880,right=938,open_left=true,open_right=true,segments={880,938,-50,-50}},
    },walls={},ropes={},candidates={walk={},step={},jumpup={1,2,944,928,50},drop={},rope={}}}))
local wide_edge=assert(terrain.plan(wide_graph,1,2,{speed=100,max_jump_height=77.00625}))[1]
mover = move.new(wide_graph)
begin(wide_edge)
world.character={x=3398,y=0,on_ground=true}
game.character = {physics={x=3398,velocity={x=0}}}
action, direction = nil, nil
assert(step(mover,ctx,world)=="running" and action==nil)
for i, x in ipairs({3298,2798,2298,1798,1298,1100}) do
    ctx.tick.time = i
    world.character.x = x
    game.character.physics.x = x
    game.character.physics.velocity.x = -100
    status, reason = step(mover,ctx,world)
    assert(status=="running" and direction=="left" and action==nil and mover.retries==0,
        "far approach must walk left without failing, jumping or retrying")
end
world.character.x=mover.runup_target;game.character.physics.x=mover.runup_target;ctx.tick.time=6.25
status, reason = step(mover,ctx,world)
assert(status=="running" and direction==nil and action==nil and mover.retries==0,
    "stop at the safe run-up point before settling")
game.character.physics.velocity.x = 0; ctx.tick.time = 6.35
status, reason = step(mover,ctx,world)
assert(status=="running" and action==nil and mover.retries==0,
    "settling must not jump or retry")
ctx.tick.time = 6.45
status, reason = step(mover,ctx,world)
assert(status=="running" and direction=="left" and action==nil and mover.retries==0,
    "run up left after settling")
world.character.x=mover.runup_launch_x;game.character.physics.x=mover.runup_launch_x
game.character.physics.velocity.x=-100;ctx.tick.time=6.65
assert(step(mover,ctx,world)=="running" and direction=="left" and action=="jump" and mover.retries==0,
    "jump left inside the launch window")
world.character.on_ground=false; world.character.y=-11; ctx.tick.time=6.75
assert(step(mover,ctx,world)=="running")
world.character.on_ground=true; world.character.x=928; world.character.y=-50
assert(step(mover,ctx,world)=="done" and direction==nil and mover.retries==0,
    "land on the destination platform without retrying")
-- Scene 29: starting exactly on the source edge can move inward safely.
terrain.platform_at = function(_, _, y) return y < 370 and 2 or 1 end
local graph29=assert(terrain.build({model=map10000.model,terrain_left=3400,terrain_right=3638,
    platforms={
        {index=1,left=3458,right=3638,open_left=true,open_right=true,segments={3458,3638,394,394}},
        {index=2,left=3400,right=3458,open_left=true,open_right=true,segments={3400,3458,334,334}},
    },walls={},ropes={},candidates={walk={},step={},jumpup={1,2,3464,3448,60},drop={},rope={}}}))
local edge29=assert(terrain.plan(graph29,1,2,{speed=100,max_jump_height=77.00625}))[1]
mover = move.new(graph29)
begin(edge29)
world.character.x, world.character.y = 3458, 394
game.character = {physics={x=3458,velocity={x=0}}}
action, direction = nil, nil
assert(step(mover,ctx,world)=="running" and action==nil and mover.retries==0)
assert(step(mover,ctx,world)=="running" and direction=="right" and action==nil and mover.retries==0,
    "move inward from the source platform edge")
world.character.x=mover.runup_target;ctx.tick.time=0.4
assert(step(mover,ctx,world)=="running" and direction==nil and action==nil and mover.retries==0)
ctx.tick.time=0.5
assert(step(mover,ctx,world)=="running" and direction==nil and action==nil)
ctx.tick.time=0.6
assert(step(mover,ctx,world)=="running" and direction=="left" and action==nil)
world.character.x=mover.runup_launch_x;game.character.physics.velocity.x=-100;ctx.tick.time=0.8
assert(step(mover,ctx,world)=="running" and direction=="left" and action=="jump" and mover.retries==0)
world.character.on_ground=false; world.character.y=380; ctx.tick.time=0.9
assert(step(mover,ctx,world)=="running")
world.character.on_ground=true;world.character.x=edge29.destination;world.character.y=334
assert(step(mover,ctx,world)=="done" and direction==nil and mover.retries==0)
terrain.platform_at = platform_at
-- #691: reduced P23 → P22 geometry from the Park capture. The last source
-- update (299) and first grounded target update (318) bracket the entire jump.
do
    local saved_map, saved_scene = world.map_id, world.scene_generation
    local geometry = {model=map10000.model,terrain_left=938,terrain_right=3548,ropes={},walls={},
        platforms={
            {index=1,left=3368,right=3548,open_left=true,open_right=true,segments={3368,3548,634,634}},
            {index=2,left=938,right=3368,open_left=true,open_right=true,segments={938,3368,574,574}},
        },candidates={walk={},step={},jumpup={1,2,3374,3358,60},drop={},rope={}}}
    local function launch(with_baseline, ambiguous, same_platform)
        geometry.platforms[3] = ambiguous and
            {index=3,left=3300,right=3360,open_left=true,open_right=true,segments={3300,3360,583,583}} or nil
        local graph = assert(terrain.build(geometry))
        local edge = assert(terrain.plan(graph,1,2,{speed=125,max_jump_height=77.00625}))[1]
        assert(edge.kind=="jumpup" and edge.from==1 and edge.to==2)
        if same_platform then
            edge.to, edge.destination = 1, 3372
            edge.directional_launch.target = {platform=1,node=1,x=3372,y=634,left=3368,right=3548}
        end
        mover = move.new(graph)
        begin(edge)
        action,direction=nil,nil
        world.map_id,world.scene_generation=100000200,2
        world.character.x,world.character.y=3495,634
        game.character={physics={update_id=269,x=3495,y=634,on_ground=true,velocity={x=0,y=0}}}
        assert(step(mover,ctx,world)=="running")
        ctx.tick.time=0.1
        assert(step(mover,ctx,world)=="running")
        ctx.tick.time=0.2
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_runup")
        world.character.x,ctx.tick.time=3375,1.12
        game.character.physics={update_id=with_baseline and 299 or nil,
            x=3374.5,y=634,on_ground=true,velocity={x=-125,y=0}}
        assert(step(mover,ctx,world)=="running" and mover.phase=="launch" and action=="jump" and direction=="left")
    end
    local function target_sample(update_id, on_ground, x, y)
        world.character.x,world.character.y=3352,574 -- display can disagree with native physics
        game.character.physics={update_id=update_id,x=x or 3352.4535,y=y or 574,on_ground=on_ground,
            velocity={x=-125,y=0}}
    end
    launch(true)
    ctx.tick.time=1.69
    target_sample(318,true)
    assert(step(mover,ctx,world)=="done" and direction==nil and action==nil and mover.airborne==nil,
        "the first fresh unique grounded target sample completes the submitted jump even without an airborne tick")
    assert(step(mover,ctx,world)=="done" and direction==nil and action==nil, "do not resubmit the finished jump")

    launch(true)
    ctx.tick.time=1.45
    assert(step(mover,ctx,world)=="running" and mover.phase=="wait" and action==nil and direction=="left")
    ctx.tick.time=1.69
    target_sample(318,true)
    assert(step(mover,ctx,world)=="done" and direction==nil and action==nil,
        "the same observation completes the edge after Jump has already been released")

    for _, case in ipairs({
        {name="stale ID",id=299,ground=true},
        {name="regressed ID",id=298,ground=true},
        {name="missing ID",ground=true},
        {name="missing launch ID",id=318,ground=true,missing_baseline=true},
        {name="unknown physical ground",id=318},
        {name="airborne physical sample",id=318,ground=false},
        {name="fresh source platform",id=318,ground=true,x=3374.5,y=634},
        {name="ambiguous grounded target",id=318,ground=true,ambiguous=true},
        {name="different scene",id=318,ground=true,other_scene=true},
        {name="different map",id=318,ground=true,other_map=true},
        {name="missing map identity",id=318,ground=true,missing_map=true},
        {name="fresh same-platform contact",id=318,ground=true,x=3374.5,y=634,same_platform=true},
    }) do
        launch(not case.missing_baseline,case.ambiguous,case.same_platform)
        ctx.tick.time=1.69
        if case.other_scene then world.scene_generation=3 end
        if case.other_map then world.map_id=100000000 end
        if case.missing_map then world.map_id=nil end
        target_sample(case.id,case.ground,case.x,case.y)
        assert(step(mover,ctx,world)=="running" and mover.phase=="wait" and action==nil,
            case.name .. " must not confirm landing")
    end
    world.map_id, world.scene_generation = saved_map, saved_scene
end
-- Adjacent 60px ledges require a modeled early launch, in both directions.
for _, sign in ipairs({1, -1}) do
    local function span(a, b, y)
        local left, right = math.min(sign*a, sign*b), math.max(sign*a, sign*b)
        return {left=left,right=right,segments={left,right,y,y}}
    end
    local platforms = {}
    for i=1,12 do platforms[i] = span(0,1,1000+i*50) end
    platforms[10], platforms[12] = span(2482,2662,154), span(2662,5168,94)
    for index,platform in ipairs(platforms) do
        platform.index,platform.open_left,platform.open_right=index,true,true
    end
    local graph = assert(terrain.build({model=map10000.model,terrain_left=-6000,terrain_right=6000,
        platforms=platforms,walls={},ropes={},candidates={walk={},step={},
            jumpup={10,12,sign*2656,sign*2672,60},drop={},rope={}}}))
    local edge = assert(terrain.plan(graph,10,12,{speed=125,max_jump_height=77}))[1]
    assert(edge.directional_launch and edge.directional_launch.mode=="jumpup")
    local function prepare(model)
        mover=move.new(graph); begin(edge)
        world.character={x=sign*2600,y=154,on_ground=true}
        game.character={movement=model,physics={velocity={x=0}}}
        action,direction=nil,nil
        return step(mover,ctx,world)
    end
    local function start_runup()
        world.character.x=mover.runup_target; ctx.tick.time=ctx.tick.time+0.1
        assert(step(mover,ctx,world)=="running" and action==nil)
        ctx.tick.time=ctx.tick.time+0.1
        assert(step(mover,ctx,world)=="running" and action==nil)
    end
    local model={max_speed=125,max_jump_height=77}
    assert(prepare(model)=="running")
    local launch=edge.directional_launch.launch_x
    assert(math.abs(mover.runup_launch_x-launch)<0.001 and (edge.x-launch)*sign>0,
        "the adjacent ledge launch is calculated before the probe")
    start_runup()
    game.character.physics.velocity.x=sign*125
    world.character.x=launch-sign*9; ctx.tick.time=0.3
    assert(step(mover,ctx,world)=="running" and action==nil, "too early must not jump")
    world.character.x=launch; ctx.tick.time=0.4
    assert(step(mover,ctx,world)=="running" and action=="jump", "launch in the modeled window")
    world.character.x=sign*2660; world.character.y=110; world.character.on_ground=false; ctx.tick.time=0.5
    assert(step(mover,ctx,world)=="running")
    world.character.x=sign*2672; world.character.y=94; world.character.on_ground=true
    assert(step(mover,ctx,world)=="done", "landing on the target completes the jump")

    assert(prepare(model)=="running"); start_runup()
    game.character.physics.velocity.x=sign*125
    world.character.x=launch; ctx.tick.time=0.4
    assert(step(mover,ctx,world)=="running" and action=="jump")
    world.character.y=110; world.character.on_ground=false; ctx.tick.time=0.5
    assert(step(mover,ctx,world)=="running")
    world.character.x=sign*2600; world.character.y=154; world.character.on_ground=true
    status,reason=step(mover,ctx,world)
    assert(status=="failed" and reason=="landing_mismatch", "landing on the source is not success")

    assert(prepare(model)=="running"); start_runup()
    game.character.physics.velocity.x=sign*125
    world.character.x=launch+sign*25; ctx.tick.time=ctx.tick.time+0.1
    status,reason=step(mover,ctx,world)
    assert(status=="failed" and reason=="runup_unavailable" and action==nil
        and mover.last_failure.detail=="launch_overshoot" and mover.last_failure.attempts==1,
        "an overshoot beyond one modeled tick fails once without jumping")

    -- Runtime movement metadata may be absent because the planner contract already
    -- captured the model; the controller still confirms observed launch velocity.
    assert(prepare({})=="running" and mover.runup_contract_source=="planner")
    start_runup();game.character.physics.velocity.x=sign*125
    world.character.x=launch;ctx.tick.time=ctx.tick.time+0.1
    assert(step(mover,ctx,world)=="running" and action=="jump")
    move.stop(mover)
end
-- Raised rope: brake before jumping, hold Up, then finish on the target platform.
local rope_graph = {ropes={{y2=356}}, platforms={
    {left=400,right=600,segments={400,600,395,395}},
    {left=400,right=600,segments={400,600,95,95}},
}}
local rope_edge = {kind="rope",from=1,to=2,x=522,destination=522,rise=-300,rope_index=1}
mover=move.new(rope_graph); begin(rope_edge)
world.character={x=522,y=395,on_ground=true}
game.character={physics={velocity={x=50}}}; action,direction=nil,nil
assert(step(mover,ctx,world)=="running" and direction==nil and action==nil)
game.character.physics.velocity.x=0; ctx.tick.time=0.1
assert(step(mover,ctx,world)=="running" and direction=="up" and action=="jump" and mover.phase=="rope_grab")
world.character.y=384; world.character.on_ground=false; ctx.tick.time=0.2
assert(step(mover,ctx,world)=="running" and mover.phase=="climb" and direction=="up" and action==nil)
world.character.y=95; world.character.on_ground=true
assert(step(mover,ctx,world)=="done" and direction==nil)
-- Timeout releases the jump and direction, retries once, then reports the grab failure.
mover=move.new(rope_graph); begin(rope_edge)
world.character={x=522,y=395,on_ground=true}; action,direction=nil,nil
assert(step(mover,ctx,world)=="running" and action=="jump")
ctx.tick.time=2
assert(step(mover,ctx,world)=="running" and mover.retries==1 and direction==nil and action==nil)
ctx.tick.time=2.1
assert(step(mover,ctx,world)=="running" and action=="jump")
ctx.tick.time=4.2
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="rope_grab_failed" and direction==nil and action==nil)
-- A retry can recover after the first unsuccessful grab.
mover=move.new(rope_graph); begin(rope_edge)
world.character={x=522,y=395,on_ground=true}; action,direction=nil,nil
assert(step(mover,ctx,world)=="running")
ctx.tick.time=2; assert(step(mover,ctx,world)=="running" and mover.retries==1)
ctx.tick.time=2.1; assert(step(mover,ctx,world)=="running" and action=="jump")
ctx.tick.time=2.2; world.character.y=384; world.character.on_ground=false
assert(step(mover,ctx,world)=="running" and mover.phase=="climb")
world.character.y=95; world.character.on_ground=true
assert(step(mover,ctx,world)=="done" and direction==nil)
-- Missing velocity requires two distinct stationary samples.
mover=move.new(rope_graph); begin(rope_edge); game.character=nil
world.character={x=522,y=395,on_ground=true}; action,direction=nil,nil
assert(step(mover,ctx,world)=="running" and action==nil and direction==nil)
world.character.x=523
assert(step(mover,ctx,world)=="running" and action==nil)
assert(step(mover,ctx,world)=="running" and action=="jump")
move.stop(mover)
-- Rope bottom at ground level and downward travel keep the direct direction.
for _, rise in ipairs({-300,300}) do
    rope_graph.ropes[1].y2=395
    mover=move.new(rope_graph); begin({kind="rope",from=1,to=2,x=522,destination=522,rise=rise,rope_index=1})
    world.character={x=522,y=395,on_ground=true}; game.character={physics={velocity={x=0}}}; action=nil
    assert(step(mover,ctx,world)=="running" and direction==(rise<0 and "up" or "down") and action==nil)
end
-- Real map geometry plus a simplified synthetic 30ms horizontal model: this
-- tests controller transitions, not the real client's physics or knockback.
local captured = assert(terrain.build(dofile("bot/test/fixtures/map_100030000.lua").navigation))
local captured_edge = assert(terrain.plan(captured, 69, 33, {speed=125,max_jump_height=77.00625}))[1]
for _, x in ipairs({-3914, -3295}) do
    for _, y in ipairs({-505, -511, -518}) do
        for _, initial_velocity in ipairs({-125, 0, 125}) do
            local fake_direction, launched, phase = nil, false, nil
            local actor = {x=x, y=y, on_ground=true}
            local velocity = initial_velocity
            local fake_player = {
                move = function(d) fake_direction=d; return true end,
                jump = function() launched=true; return true end,
                skill = function() return true end,
            }
            local fake_context = {tick={time=0,index=0},game={player=fake_player,
                character={movement={max_speed=125,max_jump_height=77.00625},physics={velocity={x=velocity}}}}}
            local fake_mover = move.new(captured)
            move.set_path(fake_mover, {captured_edge})
            local old_game = game
            game = fake_context.game
            for i=1,1000 do
                fake_context.tick.index, fake_context.tick.time = i, i*0.03
                local st, reason = move.step(fake_mover, fake_context, {character=actor})
                assert(st ~= "failed", string.format("P69 x=%s y=%s vx=%s phase=%s reason=%s",x,y,initial_velocity,tostring(fake_mover.phase),tostring(reason)))
                phase = fake_mover.phase
                if launched then break end
                if fake_direction == "right" then velocity=math.min(125,velocity+42)
                elseif fake_direction == "left" then velocity=math.max(-125,velocity-42)
                elseif velocity>0 then velocity=math.max(0,velocity-24)
                else velocity=math.min(0,velocity+24) end
                actor.x=actor.x+velocity*0.03
                fake_context.game.character.physics.velocity.x=velocity
            end
            game=old_game
            assert(launched and phase == "launch", "P69 synthetic runup must reach launch")
        end
    end
end
local edge71 = assert(terrain.plan(captured, 71, 33, {speed=125,max_jump_height=77.00625}))[1]
assert(edge71.kind == "horizontal_jump" and edge71.from == 71 and edge71.to == 68)
for _, x in ipairs({-4250, edge71.x}) do
    local fake_direction, launched, velocity = nil, false, 0
    local actor = {x=x, y=-385, on_ground=true}
    local fake_player = {move=function(d) fake_direction=d; return true end,
        jump=function() launched=true; return true end, skill=function() return true end}
    local fake_context = {tick={time=0,index=0},game={player=fake_player,character={physics={velocity={x=0}}}}}
    local fake_mover = move.new(captured); move.set_path(fake_mover,{edge71})
    local old_game = game; game=fake_context.game
    for i=1,300 do
        fake_context.tick.index, fake_context.tick.time=i,i*0.03
        local st, why=move.step(fake_mover,fake_context,{character=actor})
        assert(st ~= "failed", "P71 synthetic approach failed: "..tostring(why))
        if launched then break end
        if fake_direction=="right" then velocity=math.min(125,velocity+42)
        elseif fake_direction=="left" then velocity=math.max(-125,velocity-42)
        elseif velocity>0 then velocity=math.max(0,velocity-24)
        else velocity=math.min(0,velocity+24) end
        actor.x=actor.x+velocity*0.03
        fake_context.game.character.physics.velocity.x=velocity
    end
    game=old_game
    assert(launched,"P71 approach must submit horizontal jump in this synthetic model")
end
-- 绳通道：rope_grab（原地跳抓/走出边缘下抓）、rope_climb、rope_hop、rope_leave。
-- 附着判定只用位置步进，不依赖 GUI 下不可靠的攀爬速度字段。
-- 绳 1 下端比地面高 40px（走跳抓），绳 2 用于 rope_hop；目标平台覆盖绳轴附近，便于低水平距离跳离。
local rope_platforms = {
    {left = 0, right = 100, segments = {0, 100, 200, 200}},
    {left = 98, right = 200, segments = {98, 200, 100, 100}},
}
local rope_graph = {ropes = {
    {index = 1, x = 100, y1 = 0, y2 = 160, platforms = {}},
    {index = 2, x = 190, y1 = 0, y2 = 200, platforms = {}},
}, platforms = rope_platforms}
local grab_edge = {kind = "rope_grab", from = 1, to = 3, x = 95, destination = 100, rise = -10,
    rope_index = 1, grab_y = 190}
local climb_up_edge = {kind = "rope_climb", from = 3, to = 4, x = 100, destination = 100, rise = -110,
    target_y = 60, rope_index = 1}
local leave_edge = {kind = "rope_leave", from = 4, to = 2, x = 100, destination = 150, rise = 40,
    rope_index = 1}
local function rope_reset(edges)
    ctx.tick.time = 0
    direction, action = nil, nil
    world.character = {x = 95, y = 200, on_ground = true}
    assert(move.set_path(mover, edges))
    assert(mover.on_rope == nil and mover.rope_index == nil, "a new path clears rope attachment")
end
local function rope_tick(time, x, y, on_ground, on_rope)
    ctx.tick.time = time
    world.character = {x = x, y = y, on_ground = on_ground, on_rope = on_rope}
    return step(mover, ctx, world)
end
local status, reason
game.character = nil
game.player.move = function(value) direction = value; return true end
game.player.jump = function(value) if value == false then action = nil; return true else action = "jump"; return true end end
-- Directional grabs use planner contracts in either direction, including
-- launch-direction-opposed initial inertia that must be settled before runup.
local function planned_rope(sign,distance)
    local source_left,source_right=sign==1 and 244-distance or -260,
        sign==1 and 260 or -244+distance
    local target_left,target_right=sign==1 and 300 or -520,sign==1 and 520 or -300
    local graph=assert(terrain.build({model=dofile("bot/test/fixtures/rope_terrain.lua").navigation.model,
        terrain_left=-600,terrain_right=600,platforms={
            {index=1,left=source_left,right=source_right,open_left=true,open_right=true,
                segments={source_left,source_right,60,60}},
            {index=2,left=target_left,right=target_right,open_left=true,open_right=true,
                segments={target_left,target_right,-270,-270}},
        },walls={},ropes={{index=1,x=sign*330,y1=-260,y2=40,platforms={}}},
        candidates={walk={},step={},jumpup={},drop={},rope={}}}))
    local edge=assert(terrain.plan(graph,1,2,{speed=125,max_jump_height=77.00625}))[1]
    assert(edge.kind=="rope_grab" and edge.directional_launch)
    return graph,edge
end
for _, sign in ipairs({1, -1}) do
    for _, distance in ipairs({100, 80, 32, 20, 12}) do
        local graph,edge=planned_rope(sign,distance)
        mover=move.new(graph);rope_reset({edge})
        world.character={x=edge.x,y=60,on_ground=true}
        game.character={movement={max_speed=125},physics={velocity={x=-sign*125}}}
        assert(step(mover,ctx,world)=="running" and mover.runup_target==edge.directional_launch.start_x
            and math.abs(mover.runup_launch_x-mover.runup_target)==distance and action==nil)
        assert(step(mover,ctx,world)=="running" and direction==(sign==1 and "left" or "right"))
        world.character.x=mover.runup_target;ctx.tick.time=0.5
        assert(step(mover,ctx,world)=="running" and direction==nil and mover.phase=="directional_settle")
        ctx.tick.time=0.51
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_settle" and direction==nil,
            "opposite launch inertia must settle before runup")
        game.character.physics.velocity.x=0;ctx.tick.time=0.52
        assert(step(mover,ctx,world)=="running" and mover.phase=="directional_runup")
        world.character.x=mover.runup_launch_x-sign*8;game.character.physics.velocity.x=sign*99;ctx.tick.time=0.6
        assert(step(mover,ctx,world)=="running" and action==nil,"speed below 80% cannot launch")
        game.character.physics.velocity.x=sign*100;ctx.tick.time=0.61
        assert(step(mover,ctx,world)=="running" and action=="jump" and mover.phase=="grab"
            and direction==(sign==1 and "right" or "left"),"runup launches in the rope direction")
        assert(rope_tick(0.7,sign*280,50,false)=="running" and direction==(sign==1 and "right" or "left"),
            "keep steering until close to the rope")
        assert(rope_tick(0.8,sign*325,25,false)=="running" and direction=="up",
            "hold up once within the grab window")
        move.stop(mover)
    end
end
-- GUI-observed 2482→2524 geometry is executed from a production rope contract.
local instance_graph=assert(terrain.build({model=dofile("bot/test/fixtures/rope_terrain.lua").navigation.model,
    terrain_left=1208,terrain_right=2700,platforms={
        {index=1,left=1208,right=2482,open_left=true,open_right=true,segments={1208,2482,211,211}},
        {index=2,left=2500,right=2700,open_left=true,open_right=true,segments={2500,2700,-270,-270}},
    },walls={},ropes={{index=3,x=2524,y1=-260,y2=152,platforms={}}},
    candidates={walk={},step={},jumpup={},drop={},rope={}}}))
local instance_edge=assert(terrain.plan(instance_graph,1,2,{speed=100,max_jump_height=77.00625}))[1]
assert(instance_edge.kind=="rope_grab" and instance_edge.x==2482 and instance_edge.destination==2524)
mover=move.new(instance_graph);rope_reset({instance_edge})
world.character={x=2482,y=211,on_ground=true};game.character=nil
assert(step(mover,ctx,world)=="running" and mover.runup_target==2374 and action==nil)
assert(step(mover,ctx,world)=="running" and direction=="left")
assert(rope_tick(0.1,2450,203,false)=="running" and direction==nil and action==nil,
    "directional grab also brakes during a brief airborne approach over its source")
assert(rope_tick(0.2,2440,211,true)=="running" and direction=="left" and action==nil)
assert(rope_tick(0.5,2374,211,true)=="running" and direction==nil)
assert(rope_tick(0.6,2374,211,true)=="running" and mover.phase=="directional_runup")
assert(rope_tick(0.7,2474,211,true)=="running" and action=="jump" and direction=="right")
move.stop(mover)
-- Production rope geometry carries the unavailable contract into the mover,
-- preventing the historical grab/retry loop on this edge.
local narrow_rope_navigation=dofile("bot/test/fixtures/rope_terrain.lua").navigation
narrow_rope_navigation.platforms[1].left=244
narrow_rope_navigation.platforms[1].segments={244,260,60,60}
local narrow_rope_graph=assert(terrain.build(narrow_rope_navigation))
local narrow_rope_edge=assert(terrain.plan(narrow_rope_graph,1,2))[1]
assert(narrow_rope_edge.kind=="rope_grab"
    and narrow_rope_edge.directional_launch.unavailable=="insufficient_space")
mover=move.new(narrow_rope_graph);begin(narrow_rope_edge)
world.character={x=narrow_rope_edge.x,y=60,on_ground=true};game.character=nil
ctx.tick.time=0;direction,action="right",nil
status,reason=step(mover,ctx,world)
assert(status=="failed" and reason=="runup_unavailable" and direction==nil and action==nil
    and mover.last_failure.attempts==1 and mover.last_failure.launch_contract_source=="planner"
    and mover.last_failure.runup_launch_x==252 and mover.last_failure.runup_available_distance==0,
    "planned rope runup failure must release inputs and never retry the grab edge")

-- 原地跳抓 → 爬到绳顶 → 方向跳落到目标平台。
game.character = {physics = {velocity = {x = 0}}}
mover = move.new(rope_graph)
rope_reset({grab_edge, climb_up_edge, leave_edge})
assert(step(mover, ctx, world) == "running" and direction == "up" and action == "jump"
    and mover.phase == "grab", "a near-vertical rope_grab holds Up from the aligned launch point")
assert(rope_tick(0.1, 92, 186, false) == "running" and direction == "up" and action == "jump",
    "hold Up in the air after the directional jump")
assert(rope_tick(0.4, 98, 172, false) == "running" and direction == "up" and action == nil,
    "release the jump action after the launch window")
assert(rope_tick(0.43, 100, 176, false) == "running" and mover.on_rope == nil,
    "a slow fall near the rope is not a grab")
assert(rope_tick(0.46, 100, 179, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.49, 100, 176, false) == "running" and mover.on_rope == nil,
    "one 3px climb step is not yet proof of attachment")
assert(rope_tick(0.52, 100, 173, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.55, 100, 170, false) == "running" and mover.on_rope == true
    and mover.rope_index == 1 and direction == nil,
    "three consecutive 3px upward steps attach to the rope")
assert(step(mover, ctx, world) == "running" and direction == "up" and mover.phase == "climb",
    "rope_climb holds Up toward the higher rope node")
assert(rope_tick(0.58, 100, 100, false) == "running" and direction == "up")
assert(rope_tick(0.61, 100, 60, false) == "running" and direction == nil and mover.on_rope == true,
    "rope_climb completes within 6px of the target height and keeps the attachment")
assert(step(mover, ctx, world) == "running" and direction == "right" and action == nil
    and mover.phase == "leave", "rope_leave holds the direction for one tick before jumping")
assert(step(mover, ctx, world) == "running" and direction == "right" and action == "jump",
    "the climb jump is submitted with the direction already held")
assert(rope_tick(0.7, 120, 80, false) == "running" and direction == "right" and action == "jump",
    "rope_leave keeps the direction during the flight")
assert(rope_tick(1.0, 150, 100, true) == "done" and direction == nil and action == nil
    and mover.on_rope == nil and mover.status == "done",
    "landing on the target platform completes the leave and clears the rope state")
-- A portal endpoint completes on the confirmed rope rather than stepping off.
mover = move.new(rope_graph)
rope_reset({grab_edge, {kind="rope_climb",from=3,to=4,x=100,destination=100,rise=-110,
    target_y=60,rope_index=1,rope_portal=true}})
step(mover,ctx,world)
rope_tick(0.1,92,186,false);rope_tick(0.4,98,172,false)
rope_tick(0.43,100,176,false);rope_tick(0.46,100,179,false)
rope_tick(0.49,100,176,false);rope_tick(0.52,100,173,false);rope_tick(0.55,100,170,false)
assert(mover.on_rope==true)
assert(rope_tick(0.58,100,160,false)=="running" and direction=="up")
assert(rope_tick(0.61,100,60,false)=="done" and mover.on_rope==true and direction==nil,
    "portal climb stops attached at the target height")

-- 目标抓点明显低于平台：走出边缘下落抓取，不再按 Jump。
local walkoff_graph = {
    ropes = {{index = 1, x = 100, y1 = 210, y2 = 320, platforms = {}}},
    platforms = {{left = 0, right = 90, segments = {0, 90, 200, 200}}},
}
mover = move.new(walkoff_graph)
game.character={physics={velocity={x=70,y=90}}}
rope_reset({{kind = "rope_grab", from = 1, to = 2, x = 80, destination = 100, rise = 60,
    rope_index = 1, grab_y = 300}})
world.character.x = 80
assert(step(mover, ctx, world) == "running" and direction == "right" and action == nil
    and mover.phase == "walkoff" and mover.launch_x==nil,
    "walking toward a lower grab point is not yet a launch")
assert(rope_tick(0.1, 95, 200, false) == "running" and direction == "up" and action == nil
    and mover.phase == "grab" and mover.launch_x==95 and mover.launch_y==200
    and mover.launch_source=="airborne_observation"
    and mover.launch_velocity_x==70 and mover.launch_velocity_y==90,
    "walkoff launch diagnostics begin at the first observed airborne tick")
assert(rope_tick(0.13, 100, 210, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.16, 100, 244, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.19, 100, 241, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.22, 100, 238, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.25, 100, 235, false) == "done" and mover.on_rope == true
    and mover.status == "done", "the falling grab attaches once climbing steps appear")
-- 绳段进入脚下 20px：走到绳轴按上即可地面抓取，不提交跳跃。
local ground_graph = {
    ropes = {{index = 1, x = 100, y1 = -100, y2 = 199, platforms = {}}},
    platforms = {{left = 0, right = 120, segments = {0, 120, 200, 200}}},
}
mover = move.new(ground_graph)
game.character={physics={velocity={x=0,y=0}}}
rope_reset({{kind = "rope_grab", from = 1, to = 2, x = 80, destination = 100, rise = -1,
    rope_index = 1, grab_y = -100}})
world.character.x = 85
assert(step(mover, ctx, world) == "running" and direction == "right" and action == nil
    and mover.phase == "ground", "a rope reaching the platform is grabbed from the ground")
-- #609: knocked airborne 21px short of the rope while still over the source platform.
game.character.physics.velocity = { x = -139, y = -210 }
status, reason = rope_tick(0.03, 79, 196, false)
assert(status == "running" and reason == nil and direction == nil and action == nil,
    "airborne approach over the source must brake and keep the planned rope edge")
assert(rope_tick(0.06, 95, 192, false) == "running" and direction == nil and action == nil,
    "approaching the axis in midair before pressing Up is not a ground attachment")
game.character.physics.velocity = { x = 0, y = 0 }
assert(rope_tick(0.09, 79, 200, true) == "running" and direction == "right" and action == nil,
    "after landing on the source, resume the ground approach")
assert(rope_tick(0.1, 100, 200, true) == "running" and direction == "up" and action == nil,
    "stand on the rope axis and press Up without jumping")
assert(rope_tick(0.2, 100, 197, false) == "running" and mover.phase == "grab",
    "the ground grab leaves the ground as soon as it attaches")
assert(rope_tick(0.23, 100, 194, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.26, 100, 191, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.29, 100, 188, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.32, 100, 185, false) == "done" and mover.on_rope == true,
    "the ground grab attaches after three climb steps")
-- GUI tick 间隔 100ms 时攀爬每 tick 约 10px，附着判定必须按 tick 间隔换算而不是固定 3px。
mover = move.new(ground_graph)
rope_reset({{kind = "rope_grab", from = 1, to = 2, x = 80, destination = 100, rise = -1,
    rope_index = 1, grab_y = -100}})
ctx.tick.delta = 0.1
assert(step(mover, ctx, world) == "running" and mover.phase == "ground")
assert(rope_tick(0.1, 100, 200, true) == "running" and direction == "up")
assert(rope_tick(0.2, 100, 190, false) == "running" and mover.phase == "grab")
assert(rope_tick(0.3, 100, 180, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.4, 100, 170, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.5, 100, 160, false) == "running" and mover.on_rope == nil)
assert(rope_tick(0.6, 100, 150, false) == "done" and mover.on_rope == true,
    "100ms ticks attach after three 10px climb steps")
ctx.tick.delta = nil
mover = move.new(ground_graph)
rope_reset({{kind = "rope_grab", from = 1, to = 2, x = 80, destination = 100, rise = -1,
    rope_index = 1, grab_y = -100}})
assert(step(mover, ctx, world) == "running" and direction == "up")
status, reason = rope_tick(0.1, 125, 196, false)
assert(status == "failed" and reason == "rope_source_mismatch" and direction == nil and action == nil,
    "leaving the source platform outside the grab range still fails and releases input")
-- 没有附着就落回平台：按现有约定重试一次，第二次失败明确报 rope_grab_failed。
mover = move.new(rope_graph)
rope_reset({{kind = "rope_grab", from = 1, to = 3, x = 95, destination = 100, rise = -10,
    rope_index = 1, grab_y = 190}})
assert(step(mover, ctx, world) == "running" and action == "jump")
assert(rope_tick(0.1, 92, 186, false) == "running" and action == "jump")
status, reason = rope_tick(0.2, 95, 200, true)
assert(status == "running" and reason == nil and mover.retries == 1 and direction == nil and action == nil,
    "an unattached grab retries once after releasing the jump")
assert(rope_tick(0.23, 95, 200, true) == "running" and direction == "up" and action == "jump",
    "the retry realigns and jumps again with Up held")
assert(rope_tick(0.3, 92, 186, false) == "running")
status, reason = rope_tick(0.36, 95, 200, true)
assert(status == "failed" and reason == "rope_grab_failed" and direction == nil and action == nil,
    "a second unattached grab fails explicitly")
assert(mover.last_failure.reason == "rope_grab_failed" and mover.last_failure.kind == "rope_grab"
    and mover.last_failure.from == 1 and mover.last_failure.to == 3
    and mover.last_failure.x == 95 and mover.last_failure.destination == 100
    and mover.last_failure.landing_platform == 1 and mover.last_failure.grab_attempted == true,
    "a failed grab records the attempted action, edge and observed landing details")
-- The same terminal reason can be emitted by the pre-launch braking phase.
-- In that case no grab was attempted, even after the mover's internal retry.
local before_braking=game.character
mover=move.new(rope_graph);rope_reset({grab_edge})
game.character={physics={velocity={x=40,y=0}}}
for index=1,42 do
    status,reason=rope_tick(index*.03,95,200,true)
    assert(direction==nil and action==nil)
end
assert(status=="failed" and reason=="rope_grab_failed" and mover.last_failure.grab_attempted==false,
    "a braking timeout must not claim a grab was attempted")
game.character=before_braking
-- 向下攀爬：同一条绳上按 down 到更低的绳节点。
mover = move.new(rope_graph)
rope_reset({grab_edge, {kind = "rope_climb", from = 3, to = 4, x = 100, destination = 100,
    rise = 30, target_y = 190, rope_index = 1}})
assert(step(mover, ctx, world) == "running" and direction == "up" and action == "jump")
assert(rope_tick(0.1, 92, 186, false) == "running")
assert(rope_tick(0.4, 100, 176, false) == "running")
assert(rope_tick(0.43, 100, 179, false) == "running")
assert(rope_tick(0.46, 100, 176, false) == "running")
assert(rope_tick(0.49, 100, 173, false) == "running")
assert(rope_tick(0.52, 100, 170, false) == "running" and mover.on_rope == true)
assert(step(mover, ctx, world) == "running" and direction == "down" and mover.phase == "climb",
    "rope_climb holds Down toward the lower rope node")
assert(rope_tick(0.55, 100, 180, false) == "running" and direction == "down")
assert(rope_tick(0.58, 100, 189, false) == "done" and direction == nil and mover.status == "done",
    "downward rope_climb completes within 6px of the target height")
-- Downward movement near the top must not trigger the upward top-exit path.
mover = move.new(rope_graph)
rope_reset({{kind="rope_climb",from=3,to=4,x=100,destination=100,rise=9,target_y=9,rope_index=1}})
mover.on_rope, mover.rope_index = true, 1
world.character = {x=100,y=0,on_ground=false}
assert(step(mover,ctx,world)=="running" and direction=="down" and not mover.climb_top_exit)
assert(rope_tick(0.1,100,9,false)=="done" and direction==nil)
-- 目标接近绳顶：继续按上直到原版顶端退出把角色放到上层平台。
mover = move.new(rope_graph)
rope_reset({grab_edge, {kind = "rope_climb", from = 3, to = 4, x = 100, destination = 100,
    rise = -166, target_y = -4, rope_index = 1}})
assert(step(mover, ctx, world) == "running" and action == "jump")
assert(rope_tick(0.1, 92, 186, false) == "running")
assert(rope_tick(0.4, 100, 176, false) == "running")
assert(rope_tick(0.43, 100, 179, false) == "running")
assert(rope_tick(0.46, 100, 176, false) == "running")
assert(rope_tick(0.49, 100, 173, false) == "running")
assert(rope_tick(0.52, 100, 170, false) == "running" and mover.on_rope == true)
assert(step(mover, ctx, world) == "running" and direction == "up" and mover.climb_top_exit)
assert(rope_tick(0.55, 100, 100, false) == "running" and direction == "up",
    "a top-exit climb keeps holding Up instead of stopping at the node height")
assert(rope_tick(0.58, 100, -20, true) == "done" and direction == nil and mover.status == "done",
    "the top exit completes when the original logic puts the actor back on a platform")
-- 顶端钳住不再移动时同样完成，避免卡死在绳上。
mover = move.new(rope_graph)
rope_reset({grab_edge, {kind = "rope_climb", from = 3, to = 4, x = 100, destination = 100,
    rise = -166, target_y = -4, rope_index = 1}})
assert(step(mover, ctx, world) == "running" and action == "jump")
assert(rope_tick(0.1, 92, 186, false) == "running")
assert(rope_tick(0.4, 100, 176, false) == "running")
assert(rope_tick(0.43, 100, 179, false) == "running")
assert(rope_tick(0.46, 100, 176, false) == "running")
assert(rope_tick(0.49, 100, 173, false) == "running")
assert(rope_tick(0.52, 100, 170, false) == "running" and mover.on_rope == true)
assert(step(mover, ctx, world) == "running" and direction == "up")
assert(rope_tick(0.55, 100, -4, false) == "running" and direction == "up")
assert(rope_tick(0.58, 100, -4, false) == "running")
assert(rope_tick(0.61, 100, -4, false) == "running")
assert(rope_tick(0.64, 100, -4, false) == "done" and direction == nil and mover.status == "done",
    "a clamped top exit completes after the position stops changing")
-- 绳顶同轴目标：按上自然脱绳落地，不做无意义跳跃。
local top_exit_graph = {ropes = rope_graph.ropes, platforms = {
    rope_platforms[1], {left = 98, right = 200, segments = {98, 200, -4, -4}},
}}
mover = move.new(top_exit_graph)
rope_reset({grab_edge, {kind = "rope_leave", from = 4, to = 2, x = 100, destination = 100,
    rise = -70, rope_index = 1}})
assert(step(mover, ctx, world) == "running" and action == "jump")
assert(rope_tick(0.1, 92, 186, false) == "running")
assert(rope_tick(0.4, 100, 176, false) == "running")
assert(rope_tick(0.43, 100, 179, false) == "running")
assert(rope_tick(0.46, 100, 176, false) == "running")
assert(rope_tick(0.49, 100, 173, false) == "running")
assert(rope_tick(0.52, 100, 170, false) == "running" and mover.on_rope == true)
world.character.y = -4
assert(step(mover, ctx, world) == "running" and direction == "up" and action == nil,
    "a nearly vertical leave holds Up to climb out of the rope top")
assert(rope_tick(0.55, 100, -4, true) == "done" and direction == nil and action == nil
    and mover.on_rope == nil and mover.status == "done",
    "climbing out of the top lands on the target platform and completes the leave")
-- 攀爬途中掉离绳梯：落地即失败，重试一次后终态仍是 rope_mismatch。
mover = move.new(rope_graph)
rope_reset({grab_edge, climb_up_edge})
assert(step(mover, ctx, world) == "running" and action == "jump")
assert(rope_tick(0.1, 92, 186, false) == "running")
assert(rope_tick(0.4, 100, 176, false) == "running")
assert(rope_tick(0.43, 100, 179, false) == "running")
assert(rope_tick(0.46, 100, 176, false) == "running")
assert(rope_tick(0.49, 100, 173, false) == "running")
assert(rope_tick(0.52, 100, 170, false) == "running" and mover.on_rope == true)
assert(step(mover, ctx, world) == "running" and direction == "up")
status, reason = rope_tick(0.55, 100, 200, true)
assert(status == "running" and reason == nil and mover.retries == 1 and direction == nil,
    "losing the rope during a climb retries the edge once")
status, reason = rope_tick(0.6, 100, 200, true)
assert(status == "failed" and reason == "rope_mismatch" and mover.on_rope == nil and direction == nil,
    "a detached climb fails explicitly and clears the rope state")
-- 在绳上方向+jump 跳到另一根绳，成功时切换 rope_index。
mover = move.new(rope_graph)
rope_reset({grab_edge, {kind = "rope_hop", from = 3, to = 5, x = 100, destination = 190,
    rise = -90, from_rope_index = 1, rope_index = 2, leave_y = 60, grab_y = 60}})
assert(step(mover, ctx, world) == "running" and action == "jump")
assert(rope_tick(0.1, 92, 186, false) == "running")
assert(rope_tick(0.4, 100, 176, false) == "running")
assert(rope_tick(0.43, 100, 179, false) == "running")
assert(rope_tick(0.46, 100, 176, false) == "running")
assert(rope_tick(0.49, 100, 173, false) == "running")
assert(rope_tick(0.52, 100, 170, false) == "running" and mover.on_rope == true)
assert(step(mover, ctx, world) == "running" and direction == "right" and action == nil
    and mover.phase == "hop", "rope_hop holds the direction toward the target rope")
assert(step(mover, ctx, world) == "running" and direction == "right" and action == "jump"
    and mover.phase == "hop_flight", "rope_hop submits the climb jump")
assert(rope_tick(0.55, 130, 160, false) == "running" and direction == "up",
    "rope_hop holds Up while crossing to the target rope")
assert(rope_tick(0.58, 170, 165, false) == "running" and mover.on_rope == true)
assert(rope_tick(0.61, 190, 162, false) == "running" and mover.on_rope == true)
assert(rope_tick(0.64, 190, 159, false) == "running" and mover.on_rope == true)
assert(rope_tick(0.67, 190, 156, false) == "done" and mover.rope_index == 2
    and direction == nil and mover.status == "done",
    "grabbing the next rope switches the tracked rope index")
-- 跳向另一根绳时落地：报 rope_grab_failed，重试一次后终态仍是失败。
mover = move.new(rope_graph)
rope_reset({grab_edge, {kind = "rope_hop", from = 3, to = 5, x = 100, destination = 190,
    rise = -90, from_rope_index = 1, rope_index = 2, leave_y = 60, grab_y = 60}})
assert(step(mover, ctx, world) == "running" and action == "jump")
assert(rope_tick(0.1, 92, 186, false) == "running")
assert(rope_tick(0.4, 100, 176, false) == "running")
assert(rope_tick(0.43, 100, 179, false) == "running")
assert(rope_tick(0.46, 100, 176, false) == "running")
assert(rope_tick(0.49, 100, 173, false) == "running")
assert(rope_tick(0.52, 100, 170, false) == "running" and mover.on_rope == true)
assert(step(mover, ctx, world) == "running" and direction == "right")
assert(step(mover, ctx, world) == "running" and action == "jump")
status, reason = rope_tick(0.55, 130, 170, false)
assert(status == "running" and mover.airborne and direction == "up")
status, reason = rope_tick(0.58, 140, 195, true)
assert(status == "running" and reason == nil and mover.retries == 1 and direction == nil and action == nil,
    "a missed rope hop retries once")
assert(rope_tick(0.61, 140, 195, true) == "running" and direction == "right" and action == nil)
assert(rope_tick(0.64, 140, 195, true) == "running" and direction == "right" and action == "jump")
assert(rope_tick(0.67, 150, 185, false) == "running" and mover.airborne)
status, reason = rope_tick(0.7, 150, 195, true)
assert(status == "failed" and reason == "rope_grab_failed" and direction == nil and action == nil
    and mover.on_rope == nil, "a second missed hop fails explicitly and clears the rope state")
-- 跳离时落错平台：landing_mismatch 不再重试。
mover = move.new(rope_graph)
rope_reset({grab_edge, leave_edge})
assert(step(mover, ctx, world) == "running" and action == "jump")
assert(rope_tick(0.1, 92, 186, false) == "running")
assert(rope_tick(0.4, 100, 176, false) == "running")
assert(rope_tick(0.43, 100, 179, false) == "running")
assert(rope_tick(0.46, 100, 176, false) == "running")
assert(rope_tick(0.49, 100, 173, false) == "running")
assert(rope_tick(0.52, 100, 170, false) == "running" and mover.on_rope == true)
assert(step(mover, ctx, world) == "running" and direction == "right" and action == nil)
assert(step(mover, ctx, world) == "running" and direction == "right" and action == "jump")
status, reason = rope_tick(0.55, 120, 190, false)
assert(status == "running" and mover.airborne)
status, reason = rope_tick(0.6, 50, 200, true)
assert(status == "failed" and reason == "landing_mismatch" and direction == nil and action == nil
    and mover.on_rope == nil, "landing on the wrong platform fails the leave without retrying")
assert(mover.last_failure.reason == "landing_mismatch" and mover.last_failure.kind == "rope_leave"
    and mover.last_failure.landing_platform == 1,
    "a rejected rope landing records the observed platform")
-- 实例复现：中段同轴目标不能沿绳爬到 P2，须向 P10 内侧跳离 16px。
local same_axis_platforms = {}
for i=1,10 do same_axis_platforms[i]={left=0,right=1,segments={0,1,0,0}} end
same_axis_platforms[2] = {left = 2482, right = 2662, segments = {2482, 2662, -56, -56}}
same_axis_platforms[10] = {left = 2482, right = 2662, segments = {2482, 2662, 154, 154}}
local same_axis_graph = {platforms = same_axis_platforms,
    ropes = {{index = 3, x = 2524, y1 = -54, y2 = 152}}}
local same_axis_leave = {kind = "rope_leave", from = 36, to = 10, x = 2524,
    destination = 2524, rise = 10, rope_index = 3}
for _, landing in ipairs({{2575,154,true}, {2650,154,false}, {2540,-56,false}}) do
    mover = move.new(same_axis_graph)
    rope_reset({same_axis_leave})
    mover.on_rope, mover.rope_index = true, 3
    world.character = {x = 2524, y = 144, on_ground = false}
    game.character = nil
    assert(step(mover, ctx, world) == "running" and direction == "right" and action == nil
        and mover.leave_target_x == 2540,
        "an intermediate same-axis leave pre-holds direction toward a 16px inner offset")
    assert(step(mover, ctx, world) == "running" and direction == "right" and action == "jump",
        "the direction must be held before the rope jump")
    assert(rope_tick(0.1, 2532, 135, false) == "running", "the rope jump is airborne")
    status, reason = rope_tick(0.3, landing[1], landing[2], true)
    if landing[3] then
        assert(status == "done" and direction == nil and action == nil and mover.on_rope == nil,
            "landing safely inside P10 completes the leave")
    else
        assert(status == "failed" and reason == "landing_mismatch" and direction == nil and action == nil
            and mover.on_rope == nil and mover.last_failure.target_y == 154
            and mover.last_failure.rope_top == -54 and mover.last_failure.target_left == 2482,
            "wrong platform or unsafe edge fails and records geometry")
    end
end
-- 字段校验：四类 edge 缺少执行所需字段时报 invalid_edge。
for _, edge in ipairs({
    {kind = "rope_grab", destination = 100, to = 3},
    {kind = "rope_climb", x = 100, destination = 100, to = 3},
    {kind = "rope_leave", destination = 150, to = 2},
    {kind = "rope_hop", x = 100, to = 5},
}) do
    mover = move.new(rope_graph)
    rope_reset({edge})
    status, reason = step(mover, ctx, world)
    assert(status == "failed" and reason == "invalid_edge" and direction == nil,
        "a rope edge without its required fields is invalid")
end
-- 未经过 rope_grab 的绳上边不能凭空执行，也不做无意义重试。
for _, edge in ipairs({
    {kind = "rope_climb", from = 3, to = 4, x = 100, destination = 100, target_y = 50, rope_index = 1},
    {kind = "rope_leave", from = 4, to = 2, x = 100, destination = 150, to = 2, rope_index = 1},
    {kind = "rope_hop", from = 3, to = 5, x = 100, destination = 190, rope_index = 2},
}) do
    mover = move.new(rope_graph)
    rope_reset({edge})
    status, reason = step(mover, ctx, world)
    assert(status == "failed" and reason == "rope_mismatch" and direction == nil,
        "a rope-only edge without tracked attachment fails closed")
end
-- Captured training-map geometry: raised rope8 approaches and failed landings.
do
    local graph = assert(terrain.build(dofile("bot/test/fixtures/map_104040000.lua")))
    terrain.platform_at = platform_at
    assert(platform_at(graph, 1009, -687, 70) == 20)
    assert(platform_at(graph, 958, -632, 70) == 19)
    assert(platform_at(graph, 776, -565, 70) == 18)
    local spawn=assert(platform_at(graph,1247,150,70))
    local portal_path=assert(terrain.plan(graph,spawn,nil,{speed=125,max_jump_height=77.00625,
        drop_policy="conservative",rope_target={index=8,y=-851}}))
    assert(spawn==2 and #portal_path==26 and portal_path[7].kind=="rope_grab"
        and portal_path[7].from==6 and portal_path[7].rope_index==3
        and portal_path[14].kind=="rope_grab" and portal_path[14].from==12
        and portal_path[14].rope_index==7,
        "the captured spawn must retain the production 26-edge portal plan")
    local edge20=assert(terrain.plan(graph,20,18,{speed=125,max_jump_height=77.00625}))[1]
    assert(edge20.kind=="rope_grab" and edge20.to==71 and edge20.directional_launch)
    mover = move.new(graph); rope_reset({edge20})
    game.character = nil
    world.character = {x=1009, y=-687, on_ground=true}
    assert(step(mover,ctx,world)=="running" and mover.rope_grab_start_phase=="directional_prepare" and action==nil,
        "P20 to rope8 requires a directional runup, not a ground grab")
    move.stop(mover)

    local edge19=assert(terrain.plan(graph,19,18,{speed=125,max_jump_height=77.00625}))[1]
    assert(edge19.kind=="rope_grab" and edge19.to==72 and edge19.directional_launch==nil)
    mover = move.new(graph); rope_reset({edge19})
    world.character={x=975,y=-632,on_ground=true}
    game.character={physics={velocity={x=-125}}}
    assert(step(mover,ctx,world)=="running" and direction==nil and action==nil,
        "brake before a 125px/s approach reaches the left edge")
    world.character={x=953,y=-630,on_ground=false}; ctx.tick.time=0.1
    status,reason=step(mover,ctx,world)
    assert(status=="failed" and reason=="rope_source_mismatch" and direction==nil and action==nil,
        "falling off the source edge must not continue the old grab")
    assert(mover.last_failure.from==19 and mover.last_failure.kind=="rope_grab"
        and mover.last_failure.grab_attempted==false and mover.last_failure.landing_platform==nil,
        "losing the source in midair is neither a completed grab attempt nor a landing")
    mover = move.new(graph); rope_reset({edge19})
    world.character = {x=958, y=-632, on_ground=true}
    game.character = nil
    assert(step(mover,ctx,world)=="running" and action==nil,
        "unknown velocity must be sampled before an aligned jump")
    assert(rope_tick(0.1,958,-632,true)=="running" and direction=="up" and action=="jump",
        "an aligned stationary character jumps while holding Up")
    assert(rope_tick(0.2,958,-620,false)=="running")
    status,reason=rope_tick(0.4,776,-565,true)
    assert(status=="failed" and direction==nil and action==nil,
        "landing on P18 must fail and release inputs rather than retry P19's edge")
    assert(mover.last_failure and mover.last_failure.landing_platform==18,
        "the failed grab records the observed landing platform")

    mover = move.new(graph); rope_reset({edge19})
    game.character = nil
    world.character = {x=958, y=-632, on_ground=true}
    assert(step(mover,ctx,world)=="running" and action==nil)
    assert(rope_tick(0.1,970,-632,true)=="running" and action==nil,
        "moving on P19 is not stable enough to jump")
    assert(direction ~= "right", "stabilization must not steer toward the P19 edge")
    move.stop(mover)

    -- PR583 client 6f1ff72: a collision tick can report airborne while still
    -- projected onto P12.  Keep the edge, settle, and execute the real tail to rope8.
    local tail=assert(terrain.plan(graph,12,nil,{speed=125,max_jump_height=77.00625,
        drop_policy="conservative",rope_target={index=8,y=-851}}))
    assert(#tail==13 and tail[1].kind=="rope_grab" and tail[1].from==12
        and tail[1].to==61 and tail[1].x==708 and tail[1].grab_y==-367)
    mover=move.new(graph);rope_reset(tail)
    game.character={movement={max_speed=125,max_jump_height=77.00625},
        physics={x=1148,velocity={x=0,y=0}}}
    world.character={x=1148,y=-325,on_ground=true}
    assert(step(mover,ctx,world)=="running" and mover.phase=="align" and direction=="left")
    game.character.physics.x=422;game.character.physics.velocity={x=-139,y=-210}
    assert(rope_tick(.2,422,-329,false)=="running" and mover.phase=="align"
        and direction==nil and action==nil and mover.last_failure==nil,
        "a transient airborne tick still supported by P12 must settle instead of source-mismatch")
    game.character.physics.x=422;game.character.physics.velocity={x=0,y=0}
    assert(rope_tick(.3,422,-325,true)=="running" and direction=="right")
    game.character.physics.x=708
    assert(rope_tick(.4,708,-325,true)=="running" and action=="jump")
    for sample,y in ipairs({-347,-350,-353,-356}) do
        status=rope_tick(.4+sample*.1,708,y,false)
    end
    assert(status=="running" and mover.index==2 and mover.on_rope==true)
    for index=2,6 do
        local edge=tail[index]
        assert(rope_tick(.8+index*.1,edge.x,edge.target_y,false)=="running"
            and mover.index==index+1 and mover.on_rope==true)
    end
    assert(rope_tick(1.5,tail[7].destination,-565,true)=="running"
        and mover.index==8 and mover.on_rope==nil)
    local jump=tail[8]
    game.character.physics.x=jump.x;game.character.physics.velocity={x=0,y=0}
    assert(rope_tick(1.6,jump.x,-565,true)=="running" and action=="jump")
    assert(rope_tick(1.8,jump.x,-590,false)=="running")
    assert(rope_tick(1.9,jump.destination,-632,true)=="running" and mover.index==9)
    local final_grab=tail[9]
    game.character.physics.x=final_grab.x;game.character.physics.velocity={x=0,y=0}
    assert(rope_tick(2,final_grab.x,-632,true)=="running" and action=="jump")
    for sample,y in ipairs({-648,-651,-654,-657}) do
        status=rope_tick(2+sample*.1,final_grab.destination,y,false)
    end
    assert(status=="running" and mover.index==10 and mover.on_rope==true)
    for index=10,#tail do
        local edge=tail[index]
        status=rope_tick(2.4+index*.1,edge.x,edge.target_y,false)
    end
    assert(status=="done" and mover.status=="done" and world.character.x==958
        and world.character.y==-851 and world.character.on_ground==false
        and direction==nil and action==nil,
        "the recovered production path must finish attached at the in00 rope portal")

    local ambiguous_graph=assert(terrain.build({model=graph.model,terrain_left=0,terrain_right=100,
        platforms={
            {index=1,left=0,right=100,open_left=true,open_right=true,segments={0,100,100,100}},
            {index=2,left=0,right=100,open_left=true,open_right=true,segments={0,100,120,120}},
        },walls={},ropes={{index=1,x=50,y1=0,y2=60,platforms={}}},
        candidates={walk={},step={},jumpup={},drop={},rope={}}}))
    mover=move.new(ambiguous_graph)
    rope_reset({{kind="rope_grab",from=1,to=3,x=50,destination=50,rise=-50,
        rope_index=1,grab_y=50}})
    game.character={movement={max_speed=125},physics={x=80,velocity={x=0,y=0}}}
    world.character={x=80,y=100,on_ground=true}
    assert(step(mover,ctx,world)=="running" and mover.phase=="align")
    world.character={x=50,y=110,on_ground=false};ctx.tick.time=.1
    status,reason=step(mover,ctx,world)
    assert(status=="failed" and reason=="rope_source_mismatch"
        and direction==nil and action==nil and mover.last_failure.actual_platform==nil,
        "an equal-distance airborne projection must not be treated as unique source support")
    mover=move.new(ambiguous_graph)
    rope_reset({{kind="rope_grab",from=1,to=3,x=50,destination=50,rise=-50,rope_index=1,grab_y=50}})
    world.character={x=50,y=110,on_ground=true}
    status,reason=step(mover,ctx,world)
    assert(status=="failed" and reason=="rope_source_mismatch"
        and direction==nil and action==nil and not mover.last_failure.grab_attempted,
        "grounded is not enough to launch a grab if two source platforms tie")
end

-- PR583 exact HEAD 2bf303a: execute the complete captured 103020000 P3->P5
-- route, including rope13's native top dismount and P8's below-platform rope1 grab.
do
    local graph=assert(terrain.build(dofile("bot/test/fixtures/map_103020000.lua").navigation))
    local path=assert(terrain.plan(graph,3,5,{speed=125,max_jump_height=77.00625,
        drop_policy="conservative"}))
    assert(#path==23 and path[1].rope_index==13 and path[8].rope_index==1
        and path[11].provenance=="native_drop_promoted")
    mover=move.new(graph);rope_reset(path)
    game.character={movement={max_speed=125,max_jump_height=77.00625},
        physics={x=2412,velocity={x=0,y=0}}}
    world.character={x=2412,y=575,on_ground=true}
    ctx.tick.time=0

    drive_directional_launch(path[1],575)
    for sample,y in ipairs({560,557,554,551}) do
        status=rope_tick(ctx.tick.time+sample*.03,path[1].destination,y,false)
    end
    assert(status=="running" and mover.index==2 and mover.on_rope==true)
    for index=2,5 do
        local edge=path[index]
        assert(rope_tick(ctx.tick.time+.1,edge.x,edge.target_y,false)=="running"
            and mover.index==index+1)
    end
    local rope13_top=path[6]
    assert(rope_tick(ctx.tick.time+.1,rope13_top.x,377,false)=="running"
        and mover.climb_top_exit)
    assert(rope_tick(ctx.tick.time+.1,rope13_top.x,337,false)=="running"
        and mover.index==6 and direction=="up",
        "reaching the rope axis at platform height must still drive the native top exit")
    game.character.physics.velocity={x=-269,y=-210}
    assert(rope_tick(ctx.tick.time+.1,2763,317,false)=="running"
        and mover.index==6 and mover.rope_top_exit_platform==8 and direction==nil,
        "rope13's native top kick must settle over P8 instead of rope-mismatch")
    assert(rope_tick(ctx.tick.time+.1,2755,310,false)=="running"
        and mover.index==6 and mover.rope_top_exit_platform==8 and direction==nil,
        "the latched top exit must keep waiting while upward inertia leaves the 20px projection")
    assert(rope_tick(ctx.tick.time+.1,2763,335,true)=="running" and mover.index==7)
    assert(rope_tick(ctx.tick.time+.1,2763,335,true)=="running"
        and mover.index==8 and mover.on_rope==nil)

    local rope1=path[8]
    game.character.physics.x=2763;game.character.physics.velocity={x=0,y=0}
    assert(rope_tick(ctx.tick.time+.1,2763,335,true)=="running"
        and mover.phase=="align" and direction=="right",
        "P8 must align to rope1 instead of walking off the open left edge")
    game.character.physics.x=3195;game.character.physics.velocity={x=19,y=0}
    assert(rope_tick(ctx.tick.time+.1,3195,335,true)=="running"
        and not mover.rope_drop_preheld and direction==nil and action==nil,
        "P8's observed residual speed must settle before the down-jump grab")
    game.character.physics.velocity={x=0,y=0}
    assert(rope_tick(ctx.tick.time+.1,3195,335,true)=="running"
        and mover.rope_drop_preheld and direction=="down" and action==nil)
    assert(rope_tick(ctx.tick.time+.1,3195,335,true)=="running"
        and mover.phase=="grab" and action=="jump")
    game.character.physics.velocity={}
    for _=1,7 do status=rope_tick(ctx.tick.time+.03,3195,422,false) end
    assert(status=="running" and mover.index==9 and mover.on_rope==true
        and mover.rope_node==17,
        "the static y422 snapshot must prove attachment to rope1 node17")

    local hop=path[9]
    assert(rope_tick(ctx.tick.time+.1,hop.x,422,false)=="running")
    assert(rope_tick(ctx.tick.time+.1,hop.x,422,false)=="running" and action=="jump")
    game.character.physics.velocity={}
    for _=1,7 do status=rope_tick(ctx.tick.time+.03,hop.x,422,false) end
    assert(status=="running" and mover.index==9 and mover.phase=="hop"
        and mover.hop_source_recoveries==1 and mover.rope_index==1 and mover.rope_node==17
        and direction==nil and action==nil,
        "a static reattachment to source rope1 must enter bounded hop recovery")
    assert(rope_tick(ctx.tick.time+.1,hop.x,422,false)=="running"
        and mover.phase=="hop" and direction=="right")
    assert(rope_tick(ctx.tick.time+.1,hop.x,422,false)=="running"
        and mover.phase=="hop_flight" and action=="jump")
    game.character.physics.velocity={x=125,y=-100}
    assert(rope_tick(ctx.tick.time+.03,hop.x,422,false)=="running"
        and mover.hop_clear_source and direction=="right",
        "the recovery hop must steer away instead of immediately pressing Up on rope1")
    assert(rope_tick(ctx.tick.time+.03,hop.x+15,430,false)=="running"
        and mover.hop_clear_source==nil and direction=="up",
        "Up resumes only after the recovery clears the source rope axis")
    game.character.physics.velocity={}
    for _=1,7 do status=rope_tick(ctx.tick.time+.03,hop.destination,442,false) end
    assert(status=="running" and mover.index==10 and mover.on_rope==true
        and mover.rope_index==4 and mover.rope_node==80,
        "the static y442 snapshot must prove attachment to rope4 node80")
    local leave4=path[10]
    assert(rope_tick(ctx.tick.time+.1,leave4.x,442,false)=="running")
    assert(rope_tick(ctx.tick.time+.1,leave4.x,442,false)=="running" and action=="jump")
    assert(rope_tick(ctx.tick.time+.1,3275,540,false)=="running")
    assert(rope_tick(ctx.tick.time+.1,leave4.destination,575,true)=="running"
        and mover.index==11 and mover.on_rope==nil)

    local bridge=path[11]
    game.character.physics.x=bridge.x;game.character.physics.velocity={x=0,y=0}
    drive_directional_launch(bridge,575)
    assert(rope_tick(ctx.tick.time+.1,3560,650,false)=="running")
    assert(rope_tick(ctx.tick.time+.2,bridge.destination,755,true)=="running" and mover.index==12)

    local rope12=path[12]
    game.character.physics.x=rope12.x;game.character.physics.velocity={x=0,y=0}
    assert(rope_tick(ctx.tick.time+.1,rope12.x,755,true)=="running" and action=="jump")
    for _,y in ipairs({709,706,703,700}) do
        status=rope_tick(ctx.tick.time+.03,rope12.destination,y,false)
    end
    assert(status=="running" and mover.index==13 and mover.on_rope==true)
    for index=13,20 do
        local edge=path[index]
        assert(rope_tick(ctx.tick.time+.1,edge.x,edge.target_y,false)=="running"
            and mover.index==index+1)
    end
    local rope12_top=path[21]
    assert(rope_tick(ctx.tick.time+.1,rope12_top.x,377,false)=="running"
        and mover.climb_top_exit)
    assert(rope_tick(ctx.tick.time+.1,rope12_top.x,335,true)=="running" and mover.index==22)
    assert(rope_tick(ctx.tick.time+.1,rope12_top.x,335,true)=="running"
        and mover.index==23 and mover.on_rope==nil)

    local finish=path[23]
    game.character.physics.x=finish.x;game.character.physics.velocity={x=0,y=0}
    drive_directional_launch(finish,335)
    assert(rope_tick(ctx.tick.time+.1,4185,300,false)=="running")
    status=rope_tick(ctx.tick.time+.2,finish.destination,335,true)
    assert(status=="done" and mover.status=="done" and direction==nil and action==nil,
        "the complete captured P3->P5 path must finish and release inputs")

    mover=move.new(graph);rope_reset({path[9]})
    mover.on_rope,mover.rope_index,mover.rope_node=true,1,17
    game.character={movement={max_speed=125},physics={velocity={}}}
    world.character={x=3195,y=422,on_ground=false}
    assert(step(mover,ctx,world)=="running" and mover.phase=="hop")
    assert(rope_tick(ctx.tick.time+.1,3195,422,false)=="running" and mover.phase=="hop_flight")
    for _=1,7 do assert(rope_tick(ctx.tick.time+.03,3195,442,false)=="running") end
    assert(mover.phase=="hop_flight" and mover.hop_source_recoveries==0,
        "a node from a non-source rope must not trigger source-rope recovery")
    for _=1,7 do assert(rope_tick(ctx.tick.time+.03,3195,422,false)=="running") end
    assert(mover.phase=="hop" and mover.hop_source_recoveries==1)
    assert(rope_tick(ctx.tick.time+.1,3195,422,false)=="running" and direction=="right")
    assert(rope_tick(ctx.tick.time+.1,3195,422,false)=="running" and action=="jump")
    for _=1,7 do
        status,reason=rope_tick(ctx.tick.time+.03,3195,422,false)
        if status=="failed" then break end
    end
    assert(status=="failed" and reason=="rope_grab_failed"
        and mover.last_failure.attempts==2 and direction==nil and action==nil,
        "two consecutive source-rope reattachments must fail bounded and release inputs")

    mover=move.new(graph);rope_reset({path[9]})
    mover.on_rope,mover.rope_index,mover.rope_node=true,1,17
    game.character={movement={max_speed=125},physics={velocity={x=0,y=0}}}
    world.character={x=3195,y=422,on_ground=false}
    assert(step(mover,ctx,world)=="running" and mover.phase=="hop")
    assert(rope_tick(ctx.tick.time+.1,3195,422,false)=="running" and mover.phase=="hop_flight")
    for _=1,7 do
        assert(rope_tick(ctx.tick.time+.03,3252,442,false)=="running")
    end
    assert(mover.on_rope==true and mover.rope_index==1,
        "numeric velocity at rope4's node must not prove hop attachment")
    game.character.physics.velocity={}
    for _=1,7 do
        assert(rope_tick(ctx.tick.time+.03,3252,462,false)=="running")
    end
    assert(mover.on_rope==true and mover.rope_index==1,
        "a node from the wrong rope chain must not prove rope4 attachment")
    for _,x in ipairs({3252,3267,3252,3267,3252,3252}) do
        assert(rope_tick(ctx.tick.time+.03,x,442,false)=="running")
    end
    assert(mover.on_rope==true and mover.rope_index==1 and mover.rope_static_streak==2,
        "dispersed rope4 node samples must reset instead of accumulating")
    for _=1,3 do
        assert(rope_tick(ctx.tick.time+.03,3252,450,false)=="running")
    end
    assert(mover.phase=="hop_flight" and mover.rope_index==1,
        "a velocity-null non-node freeze must not complete rope_hop")
    ctx.tick.time=mover.edge_started+mover.edge_timeout+.1
    assert(step(mover,ctx,world)=="running" and mover.retries==1)
    status,reason=step(mover,ctx,world)
    assert(status=="failed" and reason=="rope_grab_failed"
        and direction==nil and action==nil,
        "an unproven static rope_hop remains bounded and releases inputs")

    mover=move.new(graph);rope_reset({path[8]})
    game.character={movement={max_speed=125},physics={x=3195,velocity={x=0,y=0}}}
    world.character={x=3195,y=335,on_ground=true}
    assert(step(mover,ctx,world)=="running" and mover.rope_drop_preheld)
    assert(rope_tick(ctx.tick.time+.1,3195,335,true)=="running" and mover.phase=="grab")
    for _=1,3 do
        assert(rope_tick(ctx.tick.time+.03,3195,422,false)=="running")
    end
    assert(mover.on_rope==nil,
        "a numeric zero velocity at a jump apex must not prove static rope attachment")
    game.character.physics.velocity={}
    for _,x in ipairs({3195,3210,3195,3210,3195,3195}) do
        assert(rope_tick(ctx.tick.time+.03,x,422,false)=="running")
    end
    assert(mover.on_rope==nil and mover.rope_static_streak==2,
        "static rope evidence must reset whenever the actor leaves the rope axis")
    for _=1,3 do
        assert(rope_tick(ctx.tick.time+.03,3195,430,false)=="running")
    end
    assert(mover.index==1 and mover.on_rope==nil and mover.phase=="grab",
        "a velocity-null freeze away from rope1's sampled chain nodes must not prove attachment")
    ctx.tick.time=mover.edge_started+mover.edge_timeout+.1
    status,reason=step(mover,ctx,world)
    assert(status=="failed" and reason=="rope_grab_failed" and direction==nil and action==nil,
        "an unproven static rope grab remains bounded and releases inputs")

    mover=move.new(graph);rope_reset({path[6],path[7]})
    mover.on_rope,mover.rope_index=true,13
    game.character={movement={max_speed=125},physics={velocity={x=-269,y=-210}}}
    world.character={x=2784,y=377,on_ground=false}
    assert(step(mover,ctx,world)=="running" and mover.climb_top_exit)
    assert(rope_tick(ctx.tick.time+.1,2763,317,false)=="running"
        and mover.rope_top_exit_platform==8)
    status,reason=rope_tick(ctx.tick.time+.1,3000,755,true)
    assert(status=="failed" and reason=="landing_mismatch"
        and direction==nil and action==nil,
        "a latched rope13 top exit must still reject a wrong-platform landing")
end

-- #703 exact d12207b: the valid Down prehold for P11 -> rope15 can attach
-- natively at the rope top before the planned y315 node. The mover must keep
-- the real y275 attachment and climb to the planned node without adding Jump.
do
    local graph=assert(terrain.build(dofile("bot/test/fixtures/map_102000000.lua").navigation))
    local path=assert(terrain.plan(graph,11,1,{speed=125,max_jump_height=77.00625,
        drop_policy="conservative"}))
    local edge=path[1]
    assert(edge.kind=="rope_grab" and edge.rope_index==15 and edge.grab_y==315)
    mover=move.new(graph);rope_reset(path)
    world.ready,world.map_id,world.scene_generation=true,102000000,3
    world.character={x=728,y=256,on_ground=true,on_rope=false}
    game.character={movement={max_speed=125},physics={x=728,velocity={x=0,y=0}}}
    assert(step(mover,ctx,world)=="running" and mover.phase=="align" and direction=="left")
    local edge_timeout=mover.edge_timeout
    game.character.physics.x=499
    world.character={x=499,y=273,on_ground=true,on_rope=false}
    assert(step(mover,ctx,world)=="running" and mover.rope_drop_preheld
        and direction=="down" and action==nil)
    game.character.physics.x=492;game.character.physics.velocity={}
    status,reason=rope_tick(.1,492,275,false,true)
    assert(status=="running" and reason==nil and mover.phase=="climb"
        and mover.index==1 and mover.on_rope==true and mover.rope_index==15
        and mover.rope_node==nil and mover.edge_timeout==edge_timeout and mover.retries==0
        and direction=="down" and action==nil,
        "a proven early native attachment must climb from real y275 without changing its timeout or retry budget")
    assert(rope_tick(.2,492,295,false,true)=="running" and mover.index==1
        and direction=="down" and action==nil)
    assert(rope_tick(.3,492,315,false,true)=="running" and mover.index==2
        and mover.rope_node==edge.to and direction==nil and action==nil,
        "the rope grab hands off only after reaching its planned node")

    local function copy_edge(source)
        local result={}
        for key,value in pairs(source) do result[key]=value end
        return result
    end
    local function prehold(candidate,candidate_graph,tail)
        mover=move.new(candidate_graph or graph);rope_reset(tail and {candidate,tail} or {candidate})
        world.ready,world.map_id,world.scene_generation=true,102000000,3
        world.character={x=728,y=256,on_ground=true,on_rope=false}
        game.character={movement={max_speed=125},physics={x=728,velocity={x=0,y=0}}}
        assert(step(mover,ctx,world)=="running" and mover.phase=="align")
        game.character.physics.x=499
        world.character={x=499,y=273,on_ground=true,on_rope=false}
        assert(step(mover,ctx,world)=="running" and mover.rope_drop_preheld and direction=="down")
    end
    local function rejects_preattach(message,on_rope)
        status,reason=rope_tick(.1,492,275,false,on_rope)
        assert(status=="running" and reason==nil and mover.phase=="align"
            and mover.on_rope==nil and mover.rope_node==nil and direction==nil and action==nil,message)
    end

    mover=move.new(graph);rope_reset({edge})
    world.ready,world.map_id,world.scene_generation=true,102000000,3
    world.character={x=728,y=256,on_ground=true,on_rope=false}
    game.character={movement={max_speed=125},physics={x=728,velocity={x=0,y=0}}}
    assert(step(mover,ctx,world)=="running" and not mover.rope_drop_preheld)
    game.character.physics.x=492;game.character.physics.velocity={}
    rejects_preattach("on_rope without the successful Down prehold is not accepted",true)

    prehold(edge)
    rejects_preattach("unknown native rope state is not accepted",nil)

    prehold(edge)
    world.scene_generation=4
    rejects_preattach("a different scene generation cannot confirm the preheld attachment",true)

    local wrong=copy_edge(edge);wrong.rope_index=14
    prehold(wrong)
    rejects_preattach("a different planned rope is not accepted",true)

    local wrong_node=copy_edge(edge);wrong_node.to=edge.to+1
    prehold(wrong_node)
    rejects_preattach("grab_y must identify the planned node on the target rope",true)

    local portal_tail={kind="rope_climb",from=edge.to,to=edge.to+1,x=edge.destination,
        target_y=edge.grab_y-40,rope_index=edge.rope_index,rope_portal=true}
    prehold(edge,nil,portal_tail)
    rejects_preattach("rope portal movement is not widened by early attachment",true)

    prehold(edge)
    graph.ropes[#graph.ropes+1]={index=999,x=492,y1=275,y2=588,platforms={}}
    rejects_preattach("ambiguous rope geometry is not accepted",true)
    graph.ropes[#graph.ropes]=nil

    prehold(edge)
    assert(rope_tick(.1,492,275,false,true)=="running" and mover.phase=="climb")
    status,reason=rope_tick(.2,492,315,true,true)
    assert(status=="running" and reason==nil and mover.index==1 and mover.rope_node==nil
        and mover.retries==1 and direction==nil and action==nil,
        "ground contact cannot complete a preattached climb at the planned height")

    prehold(edge)
    assert(rope_tick(.1,492,275,false,true)=="running" and mover.phase=="climb")
    graph.ropes[#graph.ropes+1]={index=999,x=492,y1=275,y2=588,platforms={}}
    status,reason=rope_tick(.2,492,295,false,true)
    assert(status=="running" and reason==nil and mover.index==1 and mover.rope_node==nil
        and mover.retries==1 and direction==nil and action==nil,
        "the target rope must remain unique until the planned node is reached")
    graph.ropes[#graph.ropes]=nil

    -- #704 exact d091fc8: a completed top-climb path leaves climb_top_exit on
    -- the reusable mover. A later early Down attachment must not read that
    -- ordinary rope_climb signal while moving down to its planned grab node.
    local top_edge={kind="rope_climb",from=edge.to,to=edge.to-1,x=edge.destination,
        target_y=275,rope_index=edge.rope_index}
    local top_leave={kind="rope_leave",from=edge.to-1,to=11,x=edge.destination,
        destination=499,rope_index=edge.rope_index}
    mover=move.new(graph);rope_reset({top_edge,top_leave})
    mover.on_rope,mover.rope_index=true,edge.rope_index
    world.character={x=492,y=315,on_ground=false,on_rope=true}
    assert(step(mover,ctx,world)=="running" and mover.climb_top_exit and direction=="up")
    rope_reset(path)
    world.ready,world.map_id,world.scene_generation=true,102000000,3
    world.character={x=728,y=256,on_ground=true,on_rope=false}
    game.character={movement={max_speed=125},physics={x=728,velocity={x=0,y=0}}}
    assert(step(mover,ctx,world)=="running" and mover.climb_top_exit)
    game.character.physics.x=499
    world.character={x=499,y=273,on_ground=true,on_rope=false}
    assert(step(mover,ctx,world)=="running" and mover.rope_drop_preheld and direction=="down")
    game.character.physics.x=492;game.character.physics.velocity={}
    assert(rope_tick(.1,492,275,false,true)=="running" and mover.phase=="climb"
        and mover.index==1 and not mover.climb_top_exit and direction=="down" and action==nil,
        "an early Down attachment must not inherit a previous climb's top-exit state")
end
-- Direction slots persist independently, and releasing jump must not clear skills.
do
    local axes = {x = nil, y = "up"}
    local jump, skill = false, "attack"
    game.player.move = function(value, axis)
        if value == nil then
            if axis then axes[axis] = nil else axes.x, axes.y = nil, nil end
        elseif value == "left" or value == "right" then axes.x = value
        else axes.y = value end
        return true
    end
    game.player.jump = function(value) jump = value ~= false; return true end
    game.player.skill = function(value) skill = value; return true end
    local m = move.new({})
    assert(move.set_path(m, {{kind="walk", destination=100}}))
    world.character = {x=0, y=0, on_ground=true}
    ctx.tick.time = 0
    assert(step(m, ctx, world) == "running" and axes.x == "right" and axes.y == "up")
    move.stop(m)
    assert(axes.x == nil and axes.y == nil and not jump and skill == "attack")
    axes.x = "right"
    local saved_platform_at = terrain.platform_at
    terrain.platform_at = function() return 1 end
    m = move.new({})
    assert(move.set_path(m, {{kind="portal", shortcut_id="verified", from=1, to=2,
        x=0, y=0, destination=1000, target_y=200, map_id=1, activation="up"}}))
    world.ready, world.map_id, world.scene_generation = true, 1, 7
    assert(step(m, ctx, world) == "running")
    axes.x = "right"
    ctx.tick.time = 0.2
    assert(step(m, ctx, world) == "running" and axes.x == nil and axes.y == "up")
    jump = true
    move.stop(m)
    assert(not jump and skill == "attack" and axes.x == nil and axes.y == nil)

    m = move.new({})
    assert(move.set_path(m, {{kind="rope_grab", x=0, destination=100, grab_y=100}}))
    world.character = {x=0, y=0, on_ground=true}
    ctx.tick.time = 1
    assert(step(m, ctx, world) == "running" and axes.x == "right")
    world.character.on_ground = false
    ctx.tick.time = 1.1
    assert(step(m, ctx, world) == "running" and axes.x == nil and axes.y == "up")
    m.jump_held, jump = true, true
    move.stop_preserving_action(m)
    assert(not jump and skill == "attack" and axes.x == nil and axes.y == nil)
    terrain.platform_at = saved_platform_at
end
print("move tests ok")
