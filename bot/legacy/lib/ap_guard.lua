-- 旧常驻会话经租约和动作代理提交，共用原生 AP 选择与确认逻辑。
local guard = require("lib.profession.ap_guard")
local growth_action = require("legacy.lib.growth_action")
local M = {wants = guard.wants}

local function submit(ctx, auto_ap)
    return growth_action.submit(ctx, "ap", "auto_ap", "auto_ap", nil, auto_ap)
end

function M.step(ctx, world, observe_only)
    return guard.step(ctx, world, observe_only, submit)
end

return M
