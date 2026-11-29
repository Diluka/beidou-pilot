package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local saved = {
    move = package.loaded["lib.move"], target = package.loaded["lib.target"],
    terrain = package.loaded["lib.terrain"], world = package.loaded["lib.world"], open = io.open,
}
local calls, target_status = {}, "moving"
package.loaded["lib.move"] = {new=function(graph) return {graph=graph} end}
package.loaded["lib.terrain"] = {
    build=function() return {model={stand_height=20},platforms={{left=-400,right=400}}} end,
    platform_at=function() return 1 end,
}
package.loaded["lib.world"] = {observe=function(ctx)
    return {ready=true,map_id=100000101,scene_generation=3,now=ctx.tick.time,
        character={x=10,y=20,on_ground=true,movement={max_speed=100,max_jump_height=60}}}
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
io.open = function(path, mode)
    if path ~= "/work/bot/shop_target.conf" then return saved.open(path, mode) end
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
package.loaded["lib.world"].observe = function()
    return {ready=true,map_id=100000102,scene_generation=3,character={x=0,y=0}}
end
ctx.state={}; ctx.tick.time=0
local status, reason = tick(ctx)
assert(status == "failed" and reason == "wrong_shop_map")
io.open = saved.open
package.loaded["lib.move"],package.loaded["lib.target"] = saved.move,saved.target
package.loaded["lib.terrain"],package.loaded["lib.world"] = saved.terrain,saved.world
print("shop approach tests passed")
