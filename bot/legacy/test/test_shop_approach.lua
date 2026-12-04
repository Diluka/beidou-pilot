package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local native_file = assert(io.open("beidou-ijl15/ezorsia/NativeShopLifecycleProtocol.h"))
local native_source = native_file:read("*a"); native_file:close()
local lua_file = assert(io.open("bot/legacy/lib/npc_approach.lua"))
local lua_source = lua_file:read("*a"); lua_file:close()
local native_radius = assert(native_source:match("NativeMaximumOpenDistance%s*=%s*(%d+)"))
assert(native_radius == lua_source:match("quest%s*=%s*(%d+)"),
    "quest NPC readiness radius must match native talk admission")
assert(lua_source:match("shop%s*=%s*(%d+)") == "100",
    "shop NPC readiness radius must match the host open fence")
local saved = {
    move = package.loaded["lib.move"], target = package.loaded["lib.target"],
    terrain = package.loaded["lib.terrain"], world = package.loaded["lib.world"],
    npc_approach = package.loaded["legacy.lib.npc_approach"], open = io.open,
}
local calls, target_status, platform_result, character_on_ground = {}, "moving", 1, true
local character_x, character_y = -85, 147
package.loaded["legacy.lib.npc_approach"] = nil
package.loaded["lib.move"] = {new=function(graph) return {graph=graph} end}
package.loaded["lib.terrain"] = {
    build=function() return {model={stand_height=20},platforms={{left=-400,right=400}}} end,
    platform_at=function() return platform_result end,
}
package.loaded["lib.world"] = {observe=function(ctx)
    return {ready=true,map_id=100000101,scene_generation=3,now=ctx.tick.time,
        character={x=character_x,y=character_y,on_ground=character_on_ground,
            movement={max_speed=100,max_jump_height=60}}}
end}
package.loaded["lib.target"] = {step=function(ctx, world, nav, kind, name, ensure_mover)
    assert(ctx.state.bot and ctx.state.bot.target == "npc:1011000")
    calls[#calls+1] = {kind=kind,name=name,policy=nav.drop_policy,mover=ensure_mover()}
    if target_status == "wait" then world.character.x, world.character.y = -170, 98 end
    return target_status, target_status == "wait" and "landing_mismatch" or "arrived"
end}
local script = assert(io.open("bot/legacy/shop_approach.lua")); local source = script:read("*a"); script:close()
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
    game={player={stop=function() stops=stops+1 end},dialog={dialog_open=false},scene={npcs={
        {object_id=1002,template_id=1011000,x=-258,y=84},
    }}}}
assert(tick(ctx) == nil, "184px must keep approaching toward the host 100px gate")
assert(calls[1].kind == "npc" and calls[1].name == "1011000" and calls[1].policy == "conservative")
target_status = "arrived"; ctx.tick.time = 1
assert(tick(ctx) == nil and stops == 0, "mover arrival outside 100px must not report done or stop")
target_status = "wait"; ctx.state = {}; ctx.tick.time = 0
assert(tick(ctx) == "done" and stops == 1, "89px verified distance must complete and release movement")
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
local quest_script = assert(io.open("bot/legacy/quest_approach.lua")); local quest_source = quest_script:read("*a"); quest_script:close()
assert(quest_source:find("%-%- @tick%.budget_ms 250", 1, false), "quest approach needs bounded terrain-build tick budget")
local quest_tick = assert(load(quest_source .. "\nreturn main"))()
target_path = "/work/bot/quest_target.conf"
character_x, character_y = -85, 147
ctx.state = {}; ctx.tick.time = 0
assert(quest_tick(ctx) == "done", "quest native talk must retain its verified 200px interaction contract")
-- The Lua result is only readiness: the native interaction still validates identity and range.
target_status = "moving"
character_x, character_y = 10, 20
local npc = ctx.game.scene.npcs[1]
for _, position in ipairs({{53,170},{-110,180},{210,20}}) do
    npc.x,npc.y = position[1],position[2]
    ctx.state={}; ctx.tick.time=0
    local before_calls,before_stops = #calls,stops
    assert(quest_tick(ctx) == "done", "grounded unique NPC inside native range must be ready")
    assert(#calls == before_calls and stops == before_stops + 1, "readiness must stop without routing")
end
target_id=2001; npc.template_id=2001; npc.x,npc.y=53,170; ctx.state={}
assert(quest_tick(ctx) == "done", "range rule must apply to another NPC template")
target_id=1011000; npc.template_id=1011000
npc.x,npc.y = 211,20
ctx.state={}; local before_calls = #calls
assert(quest_tick(ctx) == nil and #calls == before_calls + 1, "outside radius keeps existing routing")
npc.x,npc.y = 53,170
character_on_ground=false; ctx.state={}; before_calls = #calls
assert(quest_tick(ctx) == nil and #calls == before_calls + 1, "airborne is never ready")
character_on_ground=true
ctx.state={}; ctx.game.scene.npcs[2] = {object_id=1003,template_id=1011000,x=53,y=170}
local duplicate, duplicate_reason = quest_tick(ctx)
assert(duplicate == "failed" and duplicate_reason == "npc_identity_not_unique", "duplicate identity must fail closed")
ctx.game.scene.npcs[2] = nil
ctx.state={npc_generation=3,npc_navigation={object_id=999,instance_id=ctx.scene.instance_id}}
local replaced, replaced_reason = quest_tick(ctx)
assert(replaced == "failed" and replaced_reason == "npc_identity_changed", "changed object must fail closed")
ctx.state={npc_generation=2}; local changed, changed_reason = quest_tick(ctx)
assert(changed == "failed" and changed_reason == "scene_changed", "stale scene must fail closed")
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
package.loaded["legacy.lib.npc_approach"] = saved.npc_approach
print("shop approach tests passed")
