local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local refuge = require("legacy.lib.refuge")

local saved_build, saved_platform_at = terrain.build, terrain.platform_at
local saved_attach, saved_step = shortcut.attach, move.step
local saved_find = refuge.find

local actions = {}
game = {
    log = function() end,
    player = {
        move = function(direction) actions[#actions + 1] = direction and "move" or "move_nil" end,
        jump = function(held) assert(held == false); actions[#actions + 1] = "jump_release" end,
        skill = function(skill_id) actions[#actions + 1] = skill_id and "skill" or "skill_nil" end,
    },
}

local graph = {model = {stand_height = 18}, platforms = {[1] = {id = 1}}}
terrain.build = function() return graph end
terrain.platform_at = function() return 1 end
shortcut.attach = function() end
move.step = function() return "done" end

local file = assert(io.open("bot/legacy/safe_spot.lua"))
local main = assert(load(file:read("*a"), "bot/legacy/safe_spot.lua"))()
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

local unavailable = context({safe_spot_mover = {status = "running"}, safe_spot_status = "moving"})
unavailable.scene.terrain = nil
local status, reason = main(unavailable)
assert(status == "failed" and reason == "observation_unavailable")
assert(actions[1] == "move_nil" and actions[2] == "jump_release",
    "observation loss must release movement and jump before failing")

refuge.find = function() return nil, "no_safe_platform" end
status, reason = main(context())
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

state = {
    safe_spot_generation = 1,
    safe_spot_graph = graph,
    safe_spot_status = "moving",
    safe_spot_mover = {},
    safe_spot_target = {platform = 1, path = {}, x = 1, y = 2},
}
refuge.find = function() return {platform = 2, path = {{kind = "walk"}}, x = 3, y = 4} end
status, reason = main(context(state))
assert(status == "failed" and reason == "safe_platform_changed",
    "arrival must revalidate that the reached platform is still safe")

terrain.build, terrain.platform_at = saved_build, saved_platform_at
shortcut.attach, move.step = saved_attach, saved_step
refuge.find = saved_find
print("safe spot tests passed")
