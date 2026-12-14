-- 在任务 NPC 所在地图按精确模板 ID 使用保守地形策略接近目标。
-- 首 tick 需构建地形图；250ms 仍保留有界 overrun abort，避免 100ms 默认值误取消。
-- @tick.budget_ms 250
local approach = require("lib.quest.npc_approach")
local management = require("lib.quest.management")

local function main(context)
    if management.blocked(context) then return "failed", "management_disabled" end
    return approach.run(context)
end
