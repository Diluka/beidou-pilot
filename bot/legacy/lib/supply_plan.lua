-- plan.conf 统一读取（R4 机械切片 A）：把主控原先四处重复的计划解析收口到
-- 本模块。只做文件读取与逐行解析，不判断分支、不缓存结果；调用方各自决定何时
-- 读取以及如何使用字段。io.open 在每次调用时从全局取，保持离线测试可以替换
-- 全局 io.open 拦截 plan.conf。
local M = {}

-- 读取 root 目录下的 plan.conf。返回：
--   text            文件原文（供 memory.travel_plan 逐字比对）
--   hunt_map        最后一条有效 hunt_map
--   safe_map        最后一条有效 safe_map
--   safe_map_count  safe_map 行数，含非法值（先计数后校验）
--   retreat_route   最后一条非空 retreat_route，缺省回退 root/route.retreat.json
--   route           最后一条非空 route，缺省回退 root/route.json
function M.read(root)
    local file = io.open(root .. "/plan.conf", "r")
    local text = file and file:read("*a") or ""
    if file then file:close() end
    local hunt_map, safe_map, safe_map_count = nil, nil, 0
    local retreat_route, route
    for line in text:gmatch("[^\r\n]+") do
        local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if key == "hunt_map" and value:match("^%d+$") then hunt_map = tonumber(value) end
        if key == "safe_map" then
            safe_map_count = safe_map_count + 1
            if value:match("^%d+$") then safe_map = tonumber(value) end
        end
        if key == "retreat_route" and value ~= "" then retreat_route = value end
        if key == "route" and value ~= "" then route = value end
    end
    return {
        text = text,
        hunt_map = hunt_map,
        safe_map = safe_map,
        safe_map_count = safe_map_count,
        retreat_route = retreat_route or root .. "/route.retreat.json",
        route = route or root .. "/route.json",
    }
end

return M
