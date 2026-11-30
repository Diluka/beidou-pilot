-- 在任务 NPC 所在地图按精确模板 ID 使用保守地形策略接近目标。
-- 大地形接近可能单 tick 需要约 500ms；750ms 仍保留有界 overrun abort。
-- @tick.budget_ms 750
local approach = require("lib.npc_approach")

local function main(context)
    return approach.run(context, "/work/bot/quest_target.conf", "quest")
end
