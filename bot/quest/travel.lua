-- 按 /work/bot/route.json 的航点逐图走到传送门；仅在观察到目标地图后推进。
-- 大型场景的首轮地形求解沿用任务导航的有界预算。
-- @tick.budget_ms 500
local travel = require("lib.quest.travel")
local world = require("lib.world")
local sustain = require("lib.quest.sustain")
local management = require("lib.quest.management")

local function main(context)
    if management.blocked(context, "travel") then return "failed", "management_disabled" end
    if not context.state.travel then
        local legs, goal = travel.load_route("/work/bot/route.json")
        if not legs then
            context.game.player.stop("owned")
            context.game.log("travel failed: route_missing")
            return "failed", "route_missing"
        end
        context.state.travel = travel.new(legs, goal)
    end
    local observed = world.observe(context)
    local handled, sustain_reason = sustain.step(context, observed)
    if handled then
        travel.suspend(context.state.travel, context)
        if sustain_reason == "character_dead" then
            context.game.player.stop("owned")
            context.game.log("travel failed: character_dead")
            return "failed", "character_dead"
        end
        return
    end
    local status, reason = travel.step(context.state.travel, context, observed)
    if status ~= "running" then return status, reason end
end
