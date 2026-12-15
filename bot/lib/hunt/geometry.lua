-- 同一份只读导航快照在主控、移动和战斗侧独立核验。不把参考高度当成几何版本。
local M = {}
local versions = setmetatable({}, {__mode = "k"})
local kinds = {"walk", "step", "jumpup", "drop", "rope"}

function M.digest(parts)
    local hash = 2166136261
    for _, part in ipairs(parts) do
        for i = 1, #part do hash = ((hash ~ part:byte(i)) * 16777619) & 0xffffffff end
        hash = ((hash ~ 124) * 16777619) & 0xffffffff
    end
    return ("t1-%08x"):format(hash)
end

function M.version(nav)
    if not nav or not nav.platforms or not nav.walls or not nav.candidates or not nav.ropes or not nav.model
        or #nav.platforms < 1 or #nav.platforms > 256 or #nav.ropes > 256 then return end
    if versions[nav] then return versions[nav] end
    local parts = {}
    local function add(values)
        if not values or #values + #parts > 16384 then return false end
        parts[#parts + 1] = ":"
        for _, value in ipairs(values) do parts[#parts + 1] = ("%.14g"):format(value) end
        return true
    end
    local model = nav.model
    add({nav.terrain_left, nav.terrain_right, model.stand_height, model.wall_margin, model.min_platform_width,
        model.jump_rise, model.drop_min, model.drop_max, model.rope_grab})
    for _, p in ipairs(nav.platforms) do
        if not add({p.index, p.left, p.right, p.open_left and 1 or 0, p.open_right and 1 or 0})
            or not add(p.segments) then return end
    end
    if not add(nav.walls) then return end
    for _, rope in ipairs(nav.ropes) do
        if not add({rope.index, rope.x, rope.y1, rope.y2}) or not add(rope.platforms) then return end
    end
    for _, kind in ipairs(kinds) do if not add(nav.candidates[kind]) then return end end
    versions[nav] = M.digest(parts)
    return versions[nav]
end

-- 仅投影原生候选的方向；不在采样路径运行寻路。超过上限时不输出残缺邻接表。
function M.edges(graph)
    local seen, rows = {}, {}
    for _, kind in ipairs(kinds) do
        local edges = graph.candidates[kind]
        for i = 1, #edges, kind == "rope" and 6 or 5 do
            local from, to = edges[i], edges[i + 1]
            local key = from * 256 + to
            if from ~= to and not seen[key] then
                if #rows == 512 then return end
                rows[#rows + 1], seen[key] = {from, to}, true
            end
        end
    end
    return rows
end

return M
