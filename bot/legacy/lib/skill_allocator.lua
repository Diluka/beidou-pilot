-- 旧常驻会话经租约和动作代理提交，共用技能选择与单点确认逻辑。
local allocator = require("lib.profession.skill_allocator")
local growth_action = require("legacy.lib.growth_action")
local M = {wants = allocator.wants}

local function submit(ctx, skill_up, skill_id)
    return growth_action.submit(ctx, "sp", "skill_up", "skill_up", {skill_id = skill_id}, function()
        return skill_up(skill_id)
    end)
end

function M.step(ctx, world, observe_only)
    return allocator.step(ctx, world, observe_only, submit)
end

return M
