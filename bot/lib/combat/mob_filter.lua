-- 共享任务只传扁平的模板编号串；不能把一次看到的对象编号冻结成名单。
local terrain = require("lib.terrain")
local band = require("lib.hunt.band")
local M = {}

function M.parse(text)
    if text == nil then return end
    -- 32 个正 int32 最多 351 字节，给任务身份、范围、技能等字段留出空间。
    if type(text) ~= "string" or text == "" or #text > 351 or text:find("^,")
        or text:find(",$") or text:find(",,", 1, true) then return nil, "invalid_mob_ids" end
    local types, count = {}, 0
    for part in text:gmatch("[^,]+") do
        local id = part:match("^[1-9]%d*$") and tonumber(part)
        if not id or id > 2147483647 or types[id] or count >= 32 then return nil, "invalid_mob_ids" end
        types[id], count = true, count + 1
    end
    return types
end

-- 物理投射的替选判断必须随候选站位重算。只有挡在射手与主攻之间、
-- 本来就可能被这一发选中的怪才可放行；挥击、射程和弹道检查仍由 hunt_range 做。
function M.projectiles(shot, graph, types, region, assignment)
    if not types or not shot.effects[1].geometry.melee_guard then return end
    shot.intervening = function(stance, target, other)
        if not other.template_id or types[other.template_id] or not other.x or not other.y
            or not band.target(assignment, other, "primary")
            or (other.x - stance.x) * (target.x - other.x) <= 0 then return false end
        if region and (other.x < region.left or other.x > region.right or other.y < region.top
            or other.y > region.bottom) then return false end
        if other.can_fly == true then return true end
        local here = terrain.platform_at(graph, stance.x, stance.y, 12)
        return here and here == terrain.platform_at(graph, other.x, other.y, 12)
    end
end

return M
