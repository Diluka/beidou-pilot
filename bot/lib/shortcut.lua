local terrain = require("lib.terrain")
local M = {catalog_version = 2}

-- 每个方向都必须由真实 GUI 单独验证；静态 pt/tm/tn 只用于精确匹配，不能推导激活语义。
-- 2026-11-29，开发服 v1.12、原版地图资源 SHA-256
-- a6c529f21d2e6792ea9fa7aeb935b9336c69b37aa583c0a8f6793831faf5fee1：
-- hp01 与 hp01_1 均由一次 Up 激活，map_id 与 scene_generation 保持不变，最终在目标坐标接地。
local verified = {
    {
        id = "v1:100000000:26:hp01:27:hp01_1",
        map_id = 100000000,
        source = {index=26, name="hp01", x=-377, y=273, type=10,
            target_map_id=100000000, target_name="hp01_1"},
        target = {index=27, name="hp01_1", x=5801, y=454, type=10,
            target_map_id=100000000, target_name="hp01"},
    },
    {
        id = "v1:100000000:27:hp01_1:26:hp01",
        map_id = 100000000,
        source = {index=27, name="hp01_1", x=5801, y=454, type=10,
            target_map_id=100000000, target_name="hp01"},
        target = {index=26, name="hp01", x=-377, y=273, type=10,
            target_map_id=100000000, target_name="hp01_1"},
    },
}

-- 2026-11-30，魔法密林 jobin00 入口实测前，原生平台候选把上层树冠拆成两个连通分量。
-- 仅在脚本门和两侧平台几何都精确匹配时补入一次 53px 垂直跳跃；执行器仍逐步确认起跳与落地。
-- 同日开发服原版 GUI 实测，魔法密林北郊 west00 路线在重叠树枝间缺少 65px 上跳边；
-- 精确匹配出口和两侧平台后，角色可落到目标平台并继续穿过 101010100 到达 101020000。
local verified_jumps = {
    {
        id = "v2:101000000:jobin00:upper-canopy",
        map_id = 101000000,
        portal = {index=26, name="jobin00", x=334, y=-3987, type=7,
            target_map_id=999999999, target_name="", script="enterMagiclibrar"},
        source = {x=-420, y=-3787, left=-508, right=1129},
        target = {x=-420, y=-3840, left=-426, right=213},
        rise = 53,
    },
    {
        id = "v2:101010000:west00:under-west-branch",
        map_id = 101010000,
        portal = {index=13, name="west00", x=-1642, y=1561, type=2,
            target_map_id=101010100, target_name="east00"},
        source = {x=-1000, y=1787, left=-1313, right=-464},
        target = {x=-1000, y=1722, left=-1728, right=-950},
        rise = 65,
    },
}

local function exact(portal, expected)
    return type(portal) == "table" and portal.index == expected.index and portal.name == expected.name
        and portal.x == expected.x and portal.y == expected.y and portal.type == expected.type
        and portal.target_map_id == expected.target_map_id and portal.target_name == expected.target_name
        and portal.script == expected.script and portal.malformed == nil
end

function M.candidates(graph, map_id, portals)
    if type(graph) ~= "table" or type(graph.model) ~= "table" or type(portals) ~= "table" then return {} end
    local by_index, name_count, index_count = {}, {}, {}
    for _, portal in ipairs(portals) do
        if type(portal) == "table" then
            if portal.index ~= nil then
                index_count[portal.index] = (index_count[portal.index] or 0) + 1
                by_index[portal.index] = portal
            end
            if portal.name ~= nil then name_count[portal.name] = (name_count[portal.name] or 0) + 1 end
        end
    end

    local result = {}
    for _, rule in ipairs(verified) do
        if rule.map_id == map_id and index_count[rule.source.index] == 1 and index_count[rule.target.index] == 1
            and name_count[rule.source.name] == 1 and name_count[rule.target.name] == 1 then
            local source, target = by_index[rule.source.index], by_index[rule.target.index]
            if exact(source, rule.source) and exact(target, rule.target) then
                local tolerance = math.min(graph.model.stand_height, 20)
                local from = terrain.platform_at(graph, source.x, source.y, tolerance)
                local to = terrain.platform_at(graph, target.x, target.y, tolerance)
                local dx, dy = source.x - target.x, source.y - target.y
                if from and to and from ~= to and dx * dx + dy * dy > 1600 then
                    result[#result + 1] = {
                        kind = "portal",
                        shortcut_id = rule.id,
                        catalog_version = M.catalog_version,
                        from = from,
                        to = to,
                        x = source.x,
                        y = source.y,
                        destination = target.x,
                        target_x = target.x,
                        target_y = target.y,
                        map_id = map_id,
                        name = source.name,
                        target_name = target.name,
                        activation = "up",
                        trigger_cost = 0.2,
                        timeout = 3,
                        landing_radius = 40,
                    }
                end
            end
        end
    end
    return result
end

function M.attach(graph, map_id, portals)
    if type(graph) ~= "table" then return nil, "graph_unavailable" end
    graph.shortcuts = M.candidates(graph, map_id, portals)
    graph.verified_jumps, graph.verified_jumpups, graph.verified_jump_edges = {}, {}, {}
    if type(graph.candidates) ~= "table" or type(graph.candidates.jumpup) ~= "table"
        or type(portals) ~= "table" then return graph.shortcuts end
    for _, rule in ipairs(verified_jumps) do
        if rule.map_id == map_id then
            local matched, count
            count = 0
            for _, portal in ipairs(portals) do
                if type(portal) == "table" and portal.index == rule.portal.index and portal.name == rule.portal.name then
                    matched, count = portal, count + 1
                end
            end
            if count == 1 and exact(matched, rule.portal) then
                local tolerance = math.min(graph.model.stand_height, 20)
                local from = terrain.platform_at(graph, rule.source.x, rule.source.y, tolerance)
                local to = terrain.platform_at(graph, rule.target.x, rule.target.y, tolerance)
                local source, target = from and graph.platforms[from], to and graph.platforms[to]
                if source and target and from ~= to and source.left == rule.source.left
                    and source.right == rule.source.right and target.left == rule.target.left
                    and target.right == rule.target.right then
                    local values = graph.verified_jumpups
                    values[#values + 1] = from
                    values[#values + 1] = to
                    values[#values + 1] = rule.source.x
                    values[#values + 1] = rule.target.x
                    values[#values + 1] = rule.rise
                    graph.verified_jumps[#graph.verified_jumps + 1] = rule.id
                    graph.verified_jump_edges[string.format("%d:%d", from, to)] = rule.id
                end
            end
        end
    end
    return graph.shortcuts
end

return M
