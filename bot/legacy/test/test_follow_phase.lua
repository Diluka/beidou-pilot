package.path = "bot/?.lua;" .. package.path
local action, edges, events, steps, inputs = nil, nil, {}, 0, {}
local imports = {"legacy.lib.follow", "lib.terrain", "lib.move", "lib.io"}
local saved = {}
for _, name in ipairs(imports) do saved[name] = package.loaded[name] end
package.loaded["legacy.lib.follow"] = {update = function() return action end}
package.loaded["lib.terrain"] = {platform_at = function() return 1 end, plan = function() return {} end}
package.loaded["lib.move"] = {set_path = function(_, path) edges = path; return true end,
    step = function() steps = steps + 1; return "running" end, stop = function() end}
package.loaded["lib.io"] = {event = function(_, name, data) events[#events+1] = {name, data} end}
local phase = dofile("bot/legacy/lib/follow_phase.lua")
local player = {move = function(v) inputs[#inputs+1] = v or "stop"; return true end,
    jump = function() return true end, skill = function() end}
local memory = {bot = { behavior_kind = "follow", config = {stop_distance = 30}}, graph = {ropes = {}, platforms = {}}, graph_generation = 1}
local context = {state = memory, tick = {time = 1}, game = {player = player, character = {movement = {max_speed = 100, max_jump_height = 70}}}, scene = {terrain = {status = "available"}}}
local world = {ready = true, scene_generation = 1, character = {x = 10, y = 0, platform = 1, on_ground = true}}
local function mover() memory.mover = {status = "running", edges = {}}; return memory.mover end
action = {kind = "move", x = 100, y = 0}
phase.step(context, world, mover, 20)
assert(edges and #edges == 1 and edges[1].kind == "walk" and edges[1].destination == 100)
assert(steps == 1 and memory.path_target.platform == 1)
-- An unowned airborne character waits rather than planning a path.
memory.mover, memory.path_target = nil, nil
world.character.on_ground = false
context.game.character.physics = {velocity = {y = 20}}
phase.step(context, world, mover, 20)
assert(memory.follow_rope_exit.phase == "wait" and memory.bot.last_error == "character_not_grounded")
assert(events[#events][1] == "follow/wait" and steps == 1)
-- Landing clears the private exit stage before resuming follow.
world.character.on_ground = true
phase.step(context, world, mover, 20)
assert(memory.follow_rope_exit == nil and steps == 2)
for _, name in ipairs(imports) do package.loaded[name] = saved[name] end
print("follow phase contract ok")
