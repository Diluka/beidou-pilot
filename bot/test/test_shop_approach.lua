package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local native_file = assert(io.open("beidou-ijl15/ezorsia/NativeShopLifecycleProtocol.h"))
local native_source = native_file:read("*a"); native_file:close()
local lua_file = assert(io.open("bot/lib/npc_approach.lua"))
local lua_source = lua_file:read("*a"); lua_file:close()
local native_radius = assert(native_source:match("NativeMaximumOpenDistance%s*=%s*(%d+)"))
assert(native_radius == lua_source:match("quest%s*=%s*(%d+)"),
    "quest NPC readiness radius must match native talk admission")
assert(lua_source:match("shop%s*=%s*(%d+)") == "100",
    "shop NPC readiness radius must match the host open fence")
local saved = {
    move = package.loaded["lib.move"], target = package.loaded["lib.target"],
    terrain = package.loaded["lib.terrain"], world = package.loaded["lib.world"],
    sustain = package.loaded["lib.sustain"],
    npc_approach = package.loaded["lib.npc_approach"], open = io.open,
}
local calls, target_status, platform_result, character_on_ground = {}, "moving", 1, true
local sustain_handled, character_available, release_supported = false, true, true
local character_x, character_y, move_on_arrived = 10, 20, true
local moves, skills = {}, {}
package.loaded["lib.npc_approach"] = nil
package.loaded["lib.move"] = {new=function(graph) return {graph=graph} end}
package.loaded["lib.terrain"] = {
    build=function() return {model={stand_height=20},platforms={{left=-400,right=400, segments = { -400, 400, 20, 20 }}}} end,
    platform_at=function() return platform_result end,
}
package.loaded["lib.world"] = {observe=function(ctx)
    return {ready=true,map_id=100000101,scene_generation=3,now=ctx.tick.time,
        character=character_available
            and {x=character_x,y=character_y,on_ground=character_on_ground,
                movement={max_speed=100,max_jump_height=60}}
            or nil}
end}
package.loaded["lib.sustain"] = { step = function() return sustain_handled end }
package.loaded["lib.target"] = {step=function(ctx, world, nav, kind, name, ensure_mover)
    assert(ctx.state.bot and ctx.state.bot.target == "npc:1011000")
    calls[#calls+1] = {kind=kind,name=name,policy=nav.drop_policy,
            point = nav.point,
            stop_distance = nav.stop_distance,mover=ensure_mover()}
    if target_status == "wait" then world.character.x, world.character.y = -170, 98 end
    if target_status == "arrived" and move_on_arrived and nav.point then
        world.character.x, world.character.y = nav.point.x, nav.point.y end
    return target_status, target_status == "wait" and "landing_mismatch" or "arrived"
end}
local script = assert(io.open("bot/shop_approach.lua")); local source = script:read("*a"); script:close()
assert(source:find("%-%- @tick%.budget_ms 250", 1, false), "shop approach needs bounded terrain-build tick budget")
local tick = assert(load(source .. "\nreturn main"))()
local target_path = "/work/bot/shop_target.conf"
local target_id = 1011000
io.open = function(path, mode)
    if path ~= target_path then return saved.open(path, mode) end
    local lines, index = {"map_id=100000101", "npc_id=" .. target_id}, 0
    return {
        lines=function() return function() index=index+1; return lines[index] end end,
        close=function() end,
    }
end
local stops = 0
local ctx = {state={},tick={time=0},scene={instance_id="scene-1",terrain={status="available",navigation={}}},
    game={player={stop=function() stops=stops+1 end,
        move=function(value) moves[#moves+1]=value or "release"; return release_supported end,
        skill=function(value) skills[#skills+1]=value or "release"; return release_supported end},scene={npcs={
        {object_id=1002,template_id=1011000,x=230,y=20},
    }}}}
assert(tick(ctx) == nil and #calls == 0, "terrain build must be isolated to one bounded tick")
target_status = "arrived"; ctx.tick.time = 1
assert(tick(ctx) == "done" and stops == 1)
assert(
    calls[1].kind == "point"
        and calls[1].point.x == 230
        and calls[1].point.y == 20
        and calls[1].policy == "conservative"
        and calls[1].stop_distance == 40
)
target_status = "wait"; ctx.game.scene.npcs[1].x,ctx.game.scene.npcs[1].y=-258,84
character_x,character_y=-85,147; ctx.state = {}; ctx.tick.time = 0
assert(tick(ctx) == nil and stops == 1)
ctx.tick.time = 1
assert(tick(ctx) == "done" and stops == 2, "89px verified distance must beat mover landing_mismatch")
target_status = "arrived"; character_x,character_y=10,20
ctx.state = {}; ctx.tick.time = 0; ctx.game.scene.npcs = {}
local calls_before_missing_npc = #calls
assert(tick(ctx) == nil and #calls == calls_before_missing_npc)
ctx.tick.time = 1
assert(tick(ctx) == nil and #calls == calls_before_missing_npc, "an initially missing NPC must wait within the bounded deadline")
ctx.game.scene.npcs = { {object_id=1002,template_id=1011000,x=230,y=20} }
ctx.tick.time = 2
assert(tick(ctx) == "done", "NPC approach must continue when the target appears on a later observation")
ctx.game.scene.npcs = nil; ctx.tick.time = 3
assert(tick(ctx) == nil, "a bound NPC must survive a transient unavailable entity observation")
ctx.game.scene.npcs = { {object_id=1002,template_id=1011000,x=230,y=20} }; ctx.tick.time = 4
assert(tick(ctx) == "done", "a bound NPC must continue after entity observation recovers")
character_x,character_y=-85,147; ctx.game.scene.npcs[1].x,ctx.game.scene.npcs[1].y=-258,84
move_on_arrived=false; target_status="moving"; ctx.state={}; ctx.tick.time=0
local calls_before_shop_gate=#calls
assert(tick(ctx) == nil and #calls == calls_before_shop_gate, "shop gate terrain build must stay isolated")
ctx.tick.time=1
assert(tick(ctx) == nil and #calls == calls_before_shop_gate+1,
    "184px must keep approaching toward the host 100px gate")
assert(calls[#calls].kind == "point" and calls[#calls].policy == "conservative")
target_status="arrived"; ctx.tick.time=2
assert(tick(ctx) == nil, "mover arrival outside 100px must not report done")
move_on_arrived=true; character_x,character_y=10,20
ctx.game.scene.npcs[1].x,ctx.game.scene.npcs[1].y=230,20
target_status, platform_result, character_on_ground = "moving", nil, false
ctx.state = {
    bot={target="npc:1011000"}, graph={model={stand_height=20}}, mover={},
    npc_generation=3, npc_started=0,
    npc_navigation={generation=3,map_id=100000101,instance_id="scene-1",started=0,
        drop_policy="conservative",moving=true,object_id=1002},
}
ctx.tick.time = 1
assert(tick(ctx) == nil, "an in-flight mover must survive transient airborne platform loss")
character_on_ground = true
local calls_before_unknown_landing = #calls
local unknown_landing_status, unknown_landing_reason = tick(ctx)
assert(unknown_landing_status == "failed" and unknown_landing_reason == "character_platform_unknown",
    "a landed mover outside known terrain must stop immediately")
assert(#calls == calls_before_unknown_landing, "unknown landed terrain must not dispatch another movement step")
platform_result, character_on_ground, target_status = 1, true, "arrived"
local quest_script = assert(io.open("bot/quest_approach.lua")); local quest_source = quest_script:read("*a"); quest_script:close()
assert(quest_source:find("%-%- @tick%.budget_ms 750", 1, false), "quest approach needs bounded terrain-build tick budget")
local quest_tick = assert(load(quest_source .. "\nreturn main"))()
target_path = "/work/bot/quest_target.conf"
character_x, character_y = -85, 147
ctx.state = {}; ctx.tick.time = 0
assert(quest_tick(ctx) == nil)
ctx.tick.time = 1
assert(quest_tick(ctx) == "done", "quest native talk must retain its verified 200px interaction contract")
-- The Lua result is only readiness: the native interaction still validates identity and range.
local ready_graph = ctx.state.graph
target_status = "moving"
character_x, character_y = 10, 20
local npc = ctx.game.scene.npcs[1]
npc.x,npc.y=230,170; ctx.state={graph=ready_graph}
local calls_before_native_foothold = #calls
assert(
    quest_tick(ctx) == nil
        and #calls == calls_before_native_foothold + 1
        and calls[#calls].point.x == 230
        and calls[#calls].point.y == 20,
    "a reachable foothold 150px from the NPC must use the native 200px interaction radius"
)
for _, position in ipairs({{53,170},{-110,180},{210,20}}) do
    npc.x,npc.y = position[1],position[2]
    ctx.state={graph=ready_graph}; ctx.tick.time=0
    local before_calls,before_stops = #calls,stops
    assert(quest_tick(ctx) == "done", "grounded unique NPC inside native range must be ready")
    assert(#calls == before_calls and stops == before_stops + 1, "readiness must stop without routing")
end
target_id=2001; npc.template_id=2001; npc.x,npc.y=53,170; ctx.state={graph=ready_graph}
assert(quest_tick(ctx) == "done", "range rule must apply to another NPC template")
target_id=1011000; npc.template_id=1011000
npc.x,npc.y = 211,20
ctx.state={graph=ready_graph}; local before_calls = #calls
assert(quest_tick(ctx) == nil and #calls == before_calls + 1, "outside radius keeps existing routing")
npc.x,npc.y = 53,100
character_on_ground=false; ctx.state={graph=ready_graph}; before_calls = #calls
local airborne_status, airborne_reason = quest_tick(ctx)
assert(airborne_status == nil and #calls == before_calls + 1,
    string.format("airborne is never ready: status=%s reason=%s calls=%d/%d",
        tostring(airborne_status), tostring(airborne_reason), #calls, before_calls))
character_on_ground=true
ctx.state={graph=ready_graph}; ctx.game.scene.npcs[2] = {object_id=1003,template_id=1011000,x=53,y=170}
local duplicate, duplicate_reason = quest_tick(ctx)
assert(duplicate == "failed" and duplicate_reason == "npc_identity_not_unique", "duplicate identity must fail closed")
ctx.game.scene.npcs[2] = nil
ctx.state={graph=ready_graph,npc_generation=3,npc_navigation={object_id=999}}
local replaced, replaced_reason = quest_tick(ctx)
assert(replaced == "failed" and replaced_reason == "npc_identity_changed", "changed object must fail closed")
ctx.state={graph=ready_graph,npc_generation=2}; local changed, changed_reason = quest_tick(ctx)
assert(changed == "failed" and changed_reason == "scene_changed", "stale scene must fail closed")
target_id=1011000; npc.template_id=1011000; npc.x,npc.y=230,20
ctx.game.scene.npcs={npc}
character_available,character_on_ground=true,true
ctx.state={graph=ready_graph}
sustain_handled = true
local move_count, skill_count = #moves, #skills
ctx.state = { graph = {}, mover = {}, npc_navigation = {} }
assert(
    quest_tick(ctx) == nil
        and ctx.state.graph == nil
        and ctx.state.mover == nil
        and ctx.state.npc_navigation == nil
        and #moves == move_count + 1
        and #skills == skill_count + 1,
    "grounded sustain must release movement and held actions before replanning"
)
character_on_ground = false
local graph, mover, navigation = {}, {}, {}
move_count, skill_count = #moves, #skills
ctx.state = { graph = graph, mover = mover, npc_navigation = navigation }
assert(
    quest_tick(ctx) == nil
        and ctx.state.graph == graph
        and ctx.state.mover == mover
        and ctx.state.npc_navigation == navigation
        and #moves == move_count
        and #skills == skill_count + 1,
    "airborne sustain must release held actions while retaining movement and the exact mover"
)
release_supported = false
local stops_before_release_failure = stops
ctx.state = { graph = {}, mover = {}, npc_navigation = {} }
assert(
    quest_tick(ctx) == nil
        and stops == stops_before_release_failure + 1
        and ctx.state.graph == nil
        and ctx.state.mover == nil
        and ctx.state.npc_navigation == nil,
    "a rejected held-action release must stop all input and discard its stale owner"
)
release_supported = true
character_available, character_on_ground = false, true
move_count, skill_count = #moves, #skills
ctx.state = { graph = {}, mover = {}, npc_navigation = {} }
assert(
    quest_tick(ctx) == nil
        and ctx.state.graph == nil
        and ctx.state.mover == nil
        and ctx.state.npc_navigation == nil
        and #moves == move_count + 1
        and #skills == skill_count + 1,
    "missing character observation must fail safe by releasing all dynamic input"
)
character_available, sustain_handled = true, false

local alternate_graph = {
    model = { stand_height = 20 },
    platforms = {
        { left = -300, right = -100, segments = { -300, -100, 96, 96 } },
        { left = -50, right = -10, segments = { -50, -10, 96, 96 } },
        { left = -20, right = 20, segments = { -20, 20, 0, 0 } },
        { left = 10, right = 20, segments = { 10, 20, 97, 97 } },
    },
}
local alternate_character = { x = -200, y = 96, on_ground = true, movement = { max_speed = 100, max_jump_height = 60 } }
local planned_targets = {}
package.loaded["lib.terrain"].build = function() return alternate_graph end
package.loaded["lib.terrain"].platform_at = function(_, x, y)
    if x <= -100 then return 1 end
    if y > 50 then return 2 end
    return 3
end
package.loaded["lib.terrain"].plan = function(_, from, to, options)
    planned_targets[#planned_targets + 1] = { from = from, to = to, policy = options.drop_policy }
    if to == 2 or to == 4 then return { { kind = "walk", from = 1, to = to } } end
    return nil, "no_path"
end
package.loaded["lib.world"].observe = function(ctx)
    return { ready = true, map_id = 100000101, scene_generation = 3, now = ctx.tick.time, character = alternate_character }
end
ctx.game.character = { movement = { max_speed = 100, max_jump_height = 60 } }
ctx.game.scene.npcs = { { object_id = 1002, template_id = 1011000, x = 0, y = 0 } }
ctx.state = {}
ctx.tick.time = 0
target_status = "moving"
local calls_before_alternate = #calls
assert(
    quest_tick(ctx) == nil and #planned_targets == 0 and #calls == calls_before_alternate,
    "alternate approach terrain build must be isolated to one bounded tick"
)
ctx.tick.time = 1
assert(
    quest_tick(ctx) == nil and #planned_targets == 1 and planned_targets[1].to == 3 and #calls == calls_before_alternate,
    "the exact NPC platform must be rejected before dispatch when it has no conservative path"
)
ctx.tick.time = 2
assert(
    quest_tick(ctx) == nil
        and #planned_targets == 2
        and planned_targets[2].to == 2
        and planned_targets[2].policy == "conservative"
        and #calls == calls_before_alternate,
    "one bounded conservative candidate plan must run per tick"
)
target_status = "failed"
ctx.tick.time = 3
assert(
    quest_tick(ctx) == nil
        and calls[#calls].kind == "point"
        and calls[#calls].point.x == -10
        and calls[#calls].point.y == 96
        and calls[#calls].stop_distance == 40,
    "a reachable foothold inside the native interaction radius must replace an unreachable NPC foothold"
)
ctx.tick.time = 4
assert(
    quest_tick(ctx) == nil and planned_targets[#planned_targets].to == 4,
    "a bounded runtime failure must advance to the next conservative foothold candidate"
)
target_status = "arrived"
ctx.tick.time = 5
assert(quest_tick(ctx) == "done", "the fallback foothold must still require observed NPC interaction range")
target_path = "/work/bot/shop_target.conf"
package.loaded["lib.world"].observe = function()
    return {ready=true,map_id=100000102,scene_generation=3,character={x=0,y=0}}
end
ctx.state={}; ctx.tick.time=0
local status, reason = tick(ctx)
assert(status == "failed" and reason == "wrong_shop_map")
io.open = saved.open
package.loaded["lib.move"],package.loaded["lib.target"] = saved.move,saved.target
package.loaded["lib.terrain"],package.loaded["lib.world"] = saved.terrain,saved.world
package.loaded["lib.sustain"], package.loaded["lib.npc_approach"] = saved.sustain, saved.npc_approach
print("shop approach tests passed")
