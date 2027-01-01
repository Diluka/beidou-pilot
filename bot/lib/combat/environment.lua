-- 共享调度和内联指令只在收发回执的方式上不同，角色、技能和场景观察取同一份事实。
local config = require("lib.config")
local world = require("lib.world")
local skills = require("lib.combat.skills")
local range = require("lib.hunt_range")

return function(ctx, now, env)
    env.context, env.bot_root = ctx, config.root(ctx)
    env.now, env.real_now = now, ctx.tick.time
    env.character, env.player = ctx.game.character, ctx.game.player
    env.navigation = function()
        local terrain = ctx.scene and ctx.scene.terrain
        return terrain and terrain.navigation
    end
    env.observe = function() return world.observe(ctx) end
    env.facing = function()
        local facing = ctx.game.world and ctx.game.world.facing
        return type(facing) == "string" and facing:lower() or nil
    end
    env.attack_terrain = function() return ctx.game.attack_terrain end
    env.resolve, env.aim = skills.choose, range.aim
    return env
end
