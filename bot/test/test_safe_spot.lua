local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local refuge = require("lib.refuge")

local saved_build, saved_platform_at = terrain.build, terrain.platform_at
local saved_attach, saved_step = shortcut.attach, move.step
local saved_find = refuge.find

local graph = {model = {stand_height = 18}, platforms = {[1] = {id = 1}}}
terrain.build = function() return graph end
terrain.platform_at = function() return 1 end
shortcut.attach = function() end
move.step = function() return "done" end

local file = assert(io.open("bot/safe_spot.lua"))
local main = assert(load(file:read("*a"), "bot/safe_spot.lua"))()
file:close()

local function context(state)
    return {
        state = state or {},
        scene = {
            map_id = 100,
            scene_generation = 1,
            terrain = {status = "available", navigation = {}, portals = {}},
        },
        game = {
            character = {x = 1, y = 2, on_ground = true},
            scene = {monsters = {}},
        },
    }
end

refuge.find = function() return nil, "no_safe_platform" end
local status, reason = main(context())
assert(status == "failed" and reason == "no_safe_platform")

refuge.find = function() return {platform = 1, path = {}, x = 1, y = 2} end
status, reason = main(context())
assert(status == "done" and reason == "already_safe")

local state = {
    safe_spot_generation = 1,
    safe_spot_graph = graph,
    safe_spot_status = "moving",
    safe_spot_mover = {},
    safe_spot_target = {platform = 1, path = {}, x = 1, y = 2},
}
status, reason = main(context(state))
assert(status == "done" and reason == "arrived_safe")

terrain.build, terrain.platform_at = saved_build, saved_platform_at
shortcut.attach, move.step = saved_attach, saved_step
refuge.find = saved_find
print("safe spot tests passed")
