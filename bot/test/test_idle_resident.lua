package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local observed, calls, stopped = nil, 0, 0
local imports = {"lib.world", "lib.terrain", "lib.shortcut", "lib.move", "lib.state", "lib.idle"}
local saved = {}
for _, name in ipairs(imports) do saved[name] = package.loaded[name] end
package.loaded["lib.world"] = {observe = function() return observed end}
package.loaded["lib.terrain"] = {build = function() return {model = {stand_height = 10}} end,
    platform_at = function(_, x, y) return x + y end}
package.loaded["lib.shortcut"] = {attach = function() end}
package.loaded["lib.move"] = {new = function() return {} end}
package.loaded["lib.state"] = {new = function() return {config = {}} end}
package.loaded["lib.idle"] = {step = function(_, world) calls = calls + 1; assert(world.character.platform == 5); return "waiting" end}
local resident = dofile("bot/lib/idle_resident.lua")
local goal = {kind = "idle", status = "ready", generation = 1, scene_generation = 2, executor_session_id = "worker", character_id = 7}
local ctx = {state = {}, tick = {script_id = "worker", time = 1, session_status = function() return {control_released = true} end},
    shared = {read = function() return {session_id = "resident-primary-goal", value = goal} end},
    game = {character = {id = 7}, player = {stop = function(scope) assert(scope == "owned"); stopped = stopped + 1; return true end}},
    scene = {terrain = {status = "available", navigation = {model = {stand_height = 10}}}}}
observed = {ready = true, scene_generation = 2, map_id = 1, character = {x = 2, y = 3}, mobs = {}}
resident.main(ctx)
assert(calls == 1)
observed = nil
resident.main(ctx)
assert(stopped == 1 and ctx.state.idle_guard == nil)
observed = {ready = true, scene_generation = 2, map_id = 1, character = {x = 2, y = 3}, mobs = {}}
resident.main(ctx)
assert(calls == 1)
goal.generation = 2
resident.main(ctx)
assert(calls == 2)
for _, name in ipairs(imports) do package.loaded[name] = saved[name] end
print("idle resident contract ok")
