-- 独立任务脚本没有主控代为撤销输入，每拍在产生新意图前核对本工作台配置。
local config = require("lib.config")
local items = require("lib.agent.condition_items")
local M = {}

function M.blocked(context, module)
    local root = config.root(context)
    if config.enabled(root, "quest") and (not module or config.enabled(root, module)) then return false end
    context.game.player.stop("owned")
    return true
end

-- 任务指定的消耗品与恢复配置都可能指向受管物品，不能借通用 use_item 绕过开关。
function M.item_enabled(root, id)
    local family = id // 10000
    if family == 203 then return config.enabled(root, "scroll") and config.enabled(root, "travel") end
    if family == 205 then return config.enabled(root, "potions") end
    if items.reserved(id) then return config.enabled(root, "buff_items") end
    if family >= 200 and family <= 202 then return config.enabled(root, "potions") end
    if family == 212 then return config.enabled(root, "pet") end
    return true
end

return M
