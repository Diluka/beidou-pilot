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
    return graph.shortcuts
end

return M
