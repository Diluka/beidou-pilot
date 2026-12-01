package.path = "bot/?.lua;" .. package.path
local world, mode, dispatch, published = nil, "arrived", 0, nil
local imports = {"lib.world", "lib.terrain", "lib.shortcut", "lib.move", "lib.target", "lib.travel"}
local saved = {}
for _, name in ipairs(imports) do saved[name] = package.loaded[name] end
package.loaded["lib.world"] = {observe = function() return world end}
package.loaded["lib.terrain"] = {build = function() return {model = {}} end, platform_at = function() return 1 end}
package.loaded["lib.shortcut"] = {attach = function() end}
package.loaded["lib.move"] = {new = function() return {} end}
package.loaded["lib.target"] = {step = function(c, _, nav, kind, target)
    assert(nav.started == c.tick.time and c.state.bot.target == kind .. ":" .. target)
    return mode, "bad_target"
end}
package.loaded["lib.travel"] = {load_route = function() return {{map = 1, portal = "p"}}, 2 end,
    new = function(legs, goal) return {legs = legs, goal = goal, index = 1} end,
    step = function(s, _, w)
        if w.map_id == 1 then dispatch = dispatch + 1; s.portal_wait = 1; s.generation = w.scene_generation; return "running" end
        assert(s.portal_wait and s.path == nil); s.portal_wait = nil; s.index = 2; return "done"
    end}
local resident = dofile("bot/lib/navigate_resident.lua")
local goal = {kind = "navigate", status = "ready", generation = 1, scene_generation = 1, executor_session_id = "worker",
    controller_session_id = "controller", character_id = 7, request_id = "a", move_kind = "npc", target = "bob"}
local ctx = {state = {}, tick = {script_id = "worker", time = 1, session_status = function() return {control_released = true} end},
 shared = {read = function() return {session_id = "resident-primary-goal", value = goal} end,
 publish = function(_, v) published = v end}, game = {character = {id = 7}, player = {stop = function() return true end}},
 scene = {instance_id = "i", terrain = {status = "available", navigation = {model = {}}}}}
world = {ready = true, scene_generation = 1, map_id = 1, character = {x = 1, y = 1}}
resident.main(ctx); assert(published.status == "arrived")
mode = "failed"; goal.request_id = "b"; goal.generation = 2
resident.main(ctx); resident.main(ctx); assert(published.status == "failed" and published.reason == "bad_target")
goal.request_id = "c"; goal.generation = 3; goal.move_kind = "map"; goal.target = "2"; goal.route_path = "/work/bot/routes/c.json"
resident.main(ctx)
local _, pending = resident.main(ctx)
assert(dispatch == 1 and pending.kind == "portal_pending" and pending.source_map_id == 1
    and pending.expected_map_id == 2 and pending.character_id == 7 and pending.controller_session_id == "controller"
    and pending.request_id == "c" and pending.deadline == 4)
world = nil
local _, retained = resident.main(ctx)
assert(retained == pending, "unavailable world must preserve the old accepted receipt")
world = {ready = true, scene_generation = 2, map_id = 2, character = {x = 1, y = 1}}
ctx.game.world = world
goal.scene_generation = 2; goal.generation = 4
local _, confirmation = resident.main(ctx)
assert(dispatch == 1 and published.status == "arrived" and confirmation == nil)
-- Bound uses the prevalidated role plan, ignores quick deadlines, and retains
-- the same accepted portal receipt across the scene handoff.
world = {ready = true, scene_generation = 3, map_id = 1, character = {x = 1, y = 1}}
ctx.game.world = world
goal.scene_generation, goal.generation, goal.request_id = 3, 5, "bound-a"
goal.move_kind, goal.target, goal.route_path, goal.deadline = "bound", "2", "/work/bot/route.json", 0
resident.main(ctx); resident.main(ctx)
assert(dispatch == 2)
world = nil; resident.main(ctx)
world = {ready = true, scene_generation = 4, map_id = 2, character = {x = 1, y = 1}}
ctx.game.world = world
goal.scene_generation, goal.generation = 4, 6
resident.main(ctx)
assert(published.request_id == "bound-a" and published.status == "arrived" and dispatch == 2)
resident.main(ctx); assert(dispatch == 2)
-- Invalid bound paths and quick map paths fail without route dispatch.
goal.generation, goal.request_id, goal.target = 7, "bound-b", "3"
goal.route_path = "/work/bot/../outside.json"
resident.main(ctx); resident.main(ctx)
assert(published.request_id == "bound-b" and published.reason == "route_unavailable")
goal.generation, goal.request_id, goal.move_kind = 8, "quick", "map"
goal.route_path, goal.deadline = "/work/bot/route.json", nil
resident.main(ctx); resident.main(ctx)
assert(published.request_id == "quick" and published.reason == "route_unavailable" and dispatch == 2)
for _, name in ipairs(imports) do package.loaded[name] = saved[name] end

-- Real travel/mover and resident gate with synthetic observations from the
-- selected rope door. Only file-loaded route and native observations are stubbed.
do
    local fixture = dofile("bot/test/fixtures/rope_terrain.lua")
    local source, destination = fixture.map_id, fixture.map_id + 1
    local real = dofile("bot/lib/navigate_resident.lua")
    local travel, observation, io_module = require("lib.travel"), require("lib.world"), require("lib.io")
    local original_load, original_observe, original_event = travel.load_route, observation.observe, io_module.event
    travel.load_route = function() return {{map=source,portal="in00",x=330,y=-120}}, destination end
    observation.observe = function(frame) return frame.game.world end
    local function check(map, generation, time, mode, new_controller, new_character, expected)
        local confirmed, up, stages = 0, 0, {}
        io_module.event = function(_, kind) if kind == "travel/portal/confirmed" then confirmed = confirmed + 1 end end
        local goal = {kind="navigate",status="ready",generation=1,scene_generation=7,executor_session_id="worker",
            controller_session_id="controller",character_id=7,request_id="r",move_kind="map",
            target=tostring(destination),route_path="/work/bot/routes/r.json"}
        local actor = {id=7,movement={max_speed=125,max_jump_height=77}}
        local observed = {ready=true,map_id=source,scene_generation=7,character={id=7,x=260,y=0,on_ground=true}}
        local frame = {state={},tick={script_id="worker",time=1,index=1,session_status=function()return {control_released=true} end},
            scene={terrain={status="available",navigation=fixture.navigation}},game={character=actor,world=observed,
                log=function() end,player={stop=function() return true end,
                    jump=function(value) assert(value==false); return true end,
                    move=function(dir, protection)
                        if dir == "up" then up = up + 1; stages[#stages+1] = protection or "climb" end
                        return true
                    end}},shared={read=function()return {session_id="resident-primary-goal",value=goal}end,
                publish=function(_,value)published=value end}}
        local function tick(at)
            frame.tick.time, frame.tick.index = at, frame.tick.index + 1
            return real.main(frame)
        end
        published = nil
        tick(1)
        local route = frame.state.navigate_request.travel
        assert(route.path and route.rope_portal and route.mover.edges[#route.mover.edges].rope_portal)
        route.mover.index, route.mover.on_rope, route.mover.rope_index = #route.mover.edges,true,route.rope_portal.index
        observed.character.x, observed.character.y, observed.character.on_ground, observed.character.on_rope = 330,-90,false,true
        if mode == "down" then route.mover.edges[route.mover.index].target_y = -60 end
        if mode == "release" then route.mover.stop_pending = true end
        if mode == "unselected" then route.rope_portal = nil end
        local _, pending = tick(1.2)
        if mode then
            assert(not route.rope_portal_armed and not frame.state.portal_receipt and up == (mode == "unselected" and 1 or 0))
        else
            assert(route.rope_portal_armed == 1.2 and not route.portal_wait and up == 1 and stages[1] == "climb")
            assert(pending.kind == "portal_pending" and pending.rope_armed_only and pending.deadline == 4.2)
            local _, again = tick(1.3)
            assert(again.deadline == pending.deadline, "continued Up must not extend the confirmation window")
        end
        local old_up = up
        observed.map_id, observed.scene_generation = map, generation
        if new_character then actor.id, goal.character_id = new_character, new_character end
        if new_controller then goal.controller_session_id = new_controller end
        goal.scene_generation, goal.generation = generation, 2
        tick(time)
        tick(time+.01)
        tick(time+.02)
        assert(published and (published.reason or published.status) == expected and up == old_up)
        assert(confirmed == (expected == "arrived" and 1 or 0), "the route confirms once and only on the expected handoff")
        goal.generation = 3
        tick(time+.03)
        tick(time+.04)
        assert(up == old_up and confirmed == (expected == "arrived" and 1 or 0), "re-authorizing the same request cannot repeat Up")
        if time >= 4.2 then assert(not frame.state.portal_receipt, "expired early receipts must stop being forwarded") end
    end
    check(destination,8,1.5,nil,nil,nil,"arrived")
    check(destination+1,8,1.5,nil,nil,nil,"portal_result_unconfirmed")
    check(destination,8,4.2,nil,nil,nil,"portal_result_unconfirmed")
    check(destination,6,1.5,nil,nil,nil,"portal_result_unconfirmed")
    check(destination,7,1.5,nil,nil,nil,"portal_result_unconfirmed")
    for _, mode in ipairs({"down","release","unselected"}) do
        check(destination,8,1.5,mode,nil,nil,"navigation_interrupted")
    end
    check(destination,8,1.5,nil,"other",nil,"portal_result_unconfirmed")
    check(destination,8,1.5,nil,nil,8,"portal_result_unconfirmed")
    travel.load_route, observation.observe, io_module.event = original_load, original_observe, original_event
end
print("navigate resident contract ok")
