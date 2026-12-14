-- @tick.gear 3
-- @tick.budget_ms 50
-- NPC/商店维护后的短距离真实移动探针；只证明当前角色输入已恢复。

local world_module = require("lib.world")
local management = require("lib.quest.management")

local function stop(context)
    context.game.player.move(nil)
    context.game.player.skill(nil)
end

local function main(context)
    if management.blocked(context) then return "failed", "management_disabled" end
    local state = context.state
    local world = world_module.observe(context)
    local character = world.character
    if not world or not world.ready or not character or type(character.x) ~= "number" then
        stop(context)
        return "failed", "character_unavailable"
    end
    if character.on_ground ~= true then
        stop(context)
        return "failed", "ground_unconfirmed"
    end
    if not state.started_at then
        state.started_at = context.tick.time
        state.origin_x = character.x
        state.direction = "right"
    end
    if math.abs(character.x - state.origin_x) >= 5 then
        stop(context)
        return "done", "movement_confirmed"
    end
    local elapsed = context.tick.time - state.started_at
    if elapsed >= 2 then
        stop(context)
        return "failed", "movement_unconfirmed"
    end
    if elapsed >= 0.8 then state.direction = "left" end
    context.game.player.skill(nil)
    if not context.game.player.move(state.direction) then
        stop(context)
        return "failed", "move_unavailable"
    end
end
