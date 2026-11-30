-- 在任务 NPC 所在地图按精确模板 ID 使用保守地形策略接近目标。
-- 大地形接近可能单 tick 需要约 500ms；750ms 仍保留有界 overrun abort。
-- @tick.budget_ms 750
local approach = require("lib.npc_approach")
local sustain = require("lib.sustain")
local world = require("lib.world")

local function main(context)
    local observed = world.observe(context)
    if sustain.step(context, observed) then
        local player = context.game.player
        local move_released = true
        if not observed.character or observed.character.on_ground ~= false then
            move_released = player.move(nil)
            context.state.graph, context.state.mover, context.state.npc_navigation = nil, nil, nil
        end
        local skill_released = player.skill(nil)
        if move_released ~= true or skill_released ~= true then
            player.stop()
            context.state.graph, context.state.mover, context.state.npc_navigation = nil, nil, nil
        end
        return
    end
    return approach.run(context, "/work/bot/quest_target.conf", "quest")
end
