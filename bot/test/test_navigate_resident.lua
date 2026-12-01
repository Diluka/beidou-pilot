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
        if w.map_id == 1 then dispatch = dispatch + 1; s.portal_wait = 1; s.generation = 1; return "running" end
        assert(s.portal_wait and s.path == nil); s.portal_wait = nil; s.index = 2; return "done"
    end}
local resident = dofile("bot/lib/navigate_resident.lua")
local goal = {kind = "navigate", status = "ready", generation = 1, scene_generation = 1, executor_session_id = "worker", character_id = 7, request_id = "a", move_kind = "npc", target = "bob"}
local ctx = {state = {}, tick = {script_id = "worker", time = 1, session_status = function() return {control_released = true} end},
 shared = {read = function() return {session_id = "resident-primary-goal", value = goal} end,
 publish = function(_, v) published = v end}, game = {character = {id = 7}, player = {stop = function() return true end}},
 scene = {instance_id = "i", terrain = {status = "available", navigation = {model = {}}}}}
world = {ready = true, scene_generation = 1, map_id = 1, character = {x = 1, y = 1}}
resident.main(ctx); assert(published.status == "arrived")
mode = "failed"; goal.request_id = "b"; goal.generation = 2
resident.main(ctx); resident.main(ctx); assert(published.status == "failed" and published.reason == "bad_target")
goal.request_id = "c"; goal.generation = 3; goal.move_kind = "map"; goal.target = "2"; goal.route_path = "/work/bot/routes/c.json"
resident.main(ctx); resident.main(ctx); assert(dispatch == 1)
world = nil; resident.main(ctx)
world = {ready = true, scene_generation = 2, map_id = 2, character = {x = 1, y = 1}}
goal.scene_generation = 2; goal.generation = 4
resident.main(ctx); assert(dispatch == 1 and published.status == "arrived")
for _, name in ipairs(imports) do package.loaded[name] = saved[name] end
print("navigate resident contract ok")
