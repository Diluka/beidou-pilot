-- 新版选场和移动在每次入图时用相同的原始记录建图。静态边只说明可以尝试，
-- 不能当作已经传送；触发和目标落地确认由执行器负责。
local terrain = require("lib.terrain")
local M = {}

local up_types = {[1] = true, [2] = true, [10] = true}
local landing_radius = 40

-- 选场和执行都只搜索本执行器能走的边。绳子按抓、爬、离分段，不能用整段 rope
-- 绕过失败的分段，也不能把旧移动才支持的绳间跳跃当成捷径。
local supported_edges = {
    walk = true,
    step = true,
    jumpup = true,
    horizontal_jump = true,
    drop = true,
    downjump = true,
    rope_grab = true,
    rope_climb = true,
    rope_leave = true,
    portal = true,
}

local function in_range(c, portal)
    local dy = c.y - portal.y
    return math.abs(c.x - portal.x) < 25 and dy > -100 and dy < 25
end

-- 入口附近也可能有跨图门或脚本门。按角色刹停后的实际坐标再查一次。
function M.can_enter(graph, edge, character)
    if not in_range(character, edge) then return false end
    for _, other in ipairs(graph.portals or {}) do
        if other.index ~= edge.source_index and other.type ~= 0 and other.x and other.y
            and in_range(character, other) then return false end
    end
    return true
end

local function endpoint(graph, portal, index_count)
    if not portal or portal.malformed or index_count[portal.index] ~= 1 or portal.script and portal.script ~= ""
        or not up_types[portal.type] and portal.type ~= 0 then return end
    local platform, match = terrain.platform_at(graph, portal.x, portal.y, 20, true)
    if platform and not match.ambiguous then return platform end
end

function M.build(data, map_id, for_refuge)
    local graph, reason = terrain.build(data and data.navigation)
    if not graph then return nil, reason end
    graph.supported_edges = supported_edges
    graph.shortcuts = {}
    graph.portals = data.portals or {}
    if not map_id or map_id == 999999999 or data.map_id and data.map_id ~= map_id then return graph end

    -- 实图上的跨图门可在攀爬途中触发（包括 type=3），不能只检查最终停留高度。
    if for_refuge then
        graph.blocked_ropes = {}
        for _, p in ipairs(graph.portals) do
            if p.x and p.y and p.type ~= 0 and p.target_map_id and p.target_map_id ~= 999999999
                and p.target_map_id ~= map_id then
                for _, rope in ipairs(graph.ropes) do
                    if math.abs(rope.x - p.x) < 25 and p.y >= math.min(rope.y1, rope.y2)
                        and p.y <= math.max(rope.y1, rope.y2) then
                        graph.blocked_ropes[rope.index] = true
                    end
                end
            end
        end
    end

    -- 先索引全部记录，不能让不合格的同名门消失后把歧义误作唯一。
    local named, counts = {}, {}
    for _, p in ipairs(graph.portals) do
        if p.name and p.name ~= "" then
            if named[p.name] == nil then named[p.name] = p else named[p.name] = false end
        end
        if p.index then counts[p.index] = (counts[p.index] or 0) + 1 end
    end
    for _, p in ipairs(graph.portals) do
        if p.target_map_id == map_id and up_types[p.type] and named[p.name] then
            local target = named[p.target_name]
            local from = endpoint(graph, p, counts)
            local to = endpoint(graph, target, counts)
            -- 同一长平台上也可以传送，但入口对齐误差不能使原地站立被判成落地。
            if from and to and (from ~= to or math.abs(p.x - target.x) > landing_radius + 16) then
                local edge = {
                    kind = "portal", activation = "up", map_id = map_id,
                    -- 同一场景内按入口和出口编号封边，保留相同平台对上的其他门和反方向。
                    shortcut_id = string.format("portal:%d:%d", p.index, target.index),
                    source_index = p.index, name = p.name, target_name = target.name,
                    from = from, x = p.x, y = p.y,
                    to = to, destination = target.x, target_y = target.y,
                    trigger_cost = 0.2, reuse_delay = 1.2, timeout = 3, landing_radius = landing_radius,
                }
                if M.can_enter(graph, edge, p) then
                    graph.shortcuts[#graph.shortcuts + 1] = edge
                end
            end
        end
    end
    return graph
end

return M
