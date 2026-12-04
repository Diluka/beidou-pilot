-- 在已核验安全商店地图中，按精确 NPC 模板 ID 使用保守地形策略接近目标。
-- 首 tick 需构建地形图；250ms 仍保留有界 overrun abort，避免 100ms 默认值误取消。
-- @tick.budget_ms 250
local approach = require("legacy.lib.npc_approach")

local function main(context)
    return approach.run(context, "/work/bot/shop_target.conf", "shop")
end
