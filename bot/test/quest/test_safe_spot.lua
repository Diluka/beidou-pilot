local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local refuge = require("lib.quest.refuge")

local saved_build, saved_platform_at = terrain.build, terrain.platform_at
local saved_attach, saved_step = shortcut.attach, move.step
local saved_find = refuge.find
local saved_game = game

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

local file = assert(io.open("bot/quest/safe_spot.lua"))
local main = assert(load(file:read("*a") .. "\nreturn main", "bot/quest/safe_spot.lua"))()
file:close()

local function context(state)
    return {
        state = state or {},
        scene = {
            map_id = 100,
            scene_generation = 1,
            terrain = {status = "available", navigation = {}, portals = {}, monster_spawns = {}},
        },
        game = {
            character = {x = 1, y = 2, on_ground = true},
            scene = {monsters = {}, monsters_complete = true},
        },
    }
end

local unavailable = context({safe_spot_mover = {status = "running"}, safe_spot_status = "moving"})
unavailable.scene.terrain = nil
local status, reason = main(unavailable)
assert(status == "failed" and reason == "observation_unavailable")
assert(actions[1] == "move_nil" and actions[2] == "jump_release",
    "observation loss must release movement and jump before failing")

local incomplete = context()
incomplete.game.scene.monsters_complete = false
status, reason = main(incomplete)
assert(status == "failed" and reason == "observation_unavailable")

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
game = saved_game

-- 同一平台可能暂时空无一物；有静态出生点时仍不能把它当成安全交接点。
local ctx = context()
local flat = {left = 0, right = 200, segments = {0, 200, 0, 0}}
local actor = {platform = 1, on_ground = true}
local world = {character = actor, mobs = {}}
local function single_platform() return {model = {stand_height = 18}, candidates = {}, platforms = {flat}} end
assert(refuge.find(ctx, world, single_platform()).platform == 1)
ctx.scene.terrain.monster_spawns = {{x = 5, y = 0}}
assert(select(2, refuge.find(ctx, world, single_platform())) == "no_safe_platform")
ctx.scene.terrain.monster_spawns = nil
assert(select(2, refuge.find(ctx, world, single_platform())) == "terrain_unavailable")
ctx.scene.terrain.monster_spawns = {}
world.mobs = {{active = true}}
assert(select(2, refuge.find(ctx, world, single_platform())) == "monster_unlocated")
world.mobs = {{active = true, platform = 1}}
assert(select(2, refuge.find(ctx, world, single_platform())) == "no_safe_platform")
actor.on_ground = false
assert(select(2, refuge.find(ctx, world, single_platform())) == "platform_unknown")
print("safe spot tests passed")
