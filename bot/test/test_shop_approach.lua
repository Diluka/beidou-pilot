package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local saved = {
    move = package.loaded["lib.move"], target = package.loaded["lib.target"],
    terrain = package.loaded["lib.terrain"], world = package.loaded["lib.world"],
    npc_approach = package.loaded["lib.npc_approach"], open = io.open,
}
local calls, target_status, platform_result, character_on_ground = {}, "moving", 1, true
package.loaded["lib.npc_approach"] = nil
package.loaded["lib.move"] = {new=function(graph) return {graph=graph} end}
package.loaded["lib.terrain"] = {
    build=function() return {model={stand_height=20},platforms={{left=-400,right=400}}} end,
    platform_at=function() return platform_result end,
}
package.loaded["lib.world"] = {observe=function(ctx)
    return {ready=true,map_id=100000101,scene_generation=3,now=ctx.tick.time,
        character={x=10,y=20,on_ground=character_on_ground,movement={max_speed=100,max_jump_height=60}}}
end}
package.loaded["lib.target"] = {step=function(ctx, world, nav, kind, name, ensure_mover)
    assert(ctx.state.bot and ctx.state.bot.target == "npc:1011000")
    calls[#calls+1] = {kind=kind,name=name,policy=nav.drop_policy,mover=ensure_mover()}
    if target_status == "wait" then world.character.x = 140 end
    return target_status, target_status == "wait" and "landing_mismatch" or "arrived"
end}
local script = assert(io.open("bot/shop_approach.lua")); local source = script:read("*a"); script:close()
assert(source:find("%-%- @tick%.budget_ms 250", 1, false), "shop approach needs bounded terrain-build tick budget")
local tick = assert(load(source .. "\nreturn main"))()
local target_path = "/work/bot/shop_target.conf"
io.open = function(path, mode)
    if path ~= target_path then return saved.open(path, mode) end
    local lines, index = {"map_id=100000101", "npc_id=1011000"}, 0
    return {
        lines=function() return function() index=index+1; return lines[index] end end,
        close=function() end,
    }
end
local stops = 0
local ctx = {state={},tick={time=0},scene={instance_id="scene-1",terrain={status="available",navigation={}}},
    game={player={stop=function() stops=stops+1 end},scene={npcs={
        {object_id=1002,template_id=1011000,x=200,y=20},
    }}}}
assert(tick(ctx) == nil)
assert(calls[1].kind == "npc" and calls[1].name == "1011000" and calls[1].policy == "conservative")
target_status = "arrived"; ctx.tick.time = 1
assert(tick(ctx) == "done" and stops == 1)
target_status = "wait"; ctx.state = {}; ctx.tick.time = 0
assert(tick(ctx) == "done" and stops == 2, "same-platform safe distance must beat mover landing_mismatch")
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
ctx.state = {}; ctx.tick.time = 0
assert(quest_tick(ctx) == "done", "quest approach must share the verified conservative NPC navigator")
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
package.loaded["lib.npc_approach"] = saved.npc_approach
print("shop approach tests passed")
