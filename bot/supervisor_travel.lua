-- 由宿主维护编排使用独立路线文件跨图，不覆盖 main.lua 的 hunt/travel 计划。
-- 大地图建图在真实客户端可能略超默认 500ms；750ms 与 NPC 接近脚本采用相同有界上限。
-- @tick.budget_ms 750
package.path = "/work/scripts/bot/?.lua;/work/scripts/bot/?/init.lua;" .. package.path
local travel = require("lib.travel")
local world = require("lib.world")
local sustain = require("lib.sustain")

local function main(context)
    if not context.state.travel then
        local legs, goal = travel.load_route("/work/bot/supervisor/route.json")
        if not legs then
            context.game.player.stop()
            context.game.log("supervisor travel failed: route_missing")
            return "failed", "route_missing"
        end
        context.state.travel = travel.new(legs, goal)
    end
    local observed = world.observe(context)
    if sustain.step(context, observed) then
        context.game.player.move(nil)
        context.state.travel.graph, context.state.travel.mover, context.state.travel.path = nil, nil, nil
        return
    end
    local status, reason = travel.step(context.state.travel, context, observed)
    if status ~= "running" then return status, reason end
end
