-- Shared spatial identity for the low-rate map and the independent encounter clock.
local band = require("lib.hunt.band")
local mailbox = require("lib.io")
local terrain = require("lib.terrain")
local M = {}

-- The navigator breaks equal-distance ties by platform index. For evidence the
-- lower index is not a better observation, and neither floor gets the sample.
function M.platform_at(graph, x, y, tolerance)
    local index, match = terrain.platform_at(graph, x, y, tolerance, true)
    if index and match.ambiguous and match.distance == match.candidates[2].distance then return nil, true end
    return index
end

-- Budget ~10 observations per station over 300 one-second samples. Split long
-- platforms in proportion to walkable length, never finer than the movement model.
function M.grid(graph)
    local grid = {cells = {}}
    local length = 0
    for _, p in ipairs(graph.platforms) do length = length + p.right - p.left + 1 end
    local width = math.max(length / 30, graph.model.min_platform_width, 1)
    for index, p in ipairs(graph.platforms) do
        local left, span = math.floor(p.left), math.floor(p.right) + 1 - math.floor(p.left)
        local count = math.max(1, math.floor(span / width))
        local row = {}
        grid[index] = row
        for i = 1, count do
            local a, b = left + (i - 1) * span // count, left + i * span // count
            local cell = {id = ("p%d:x%d-%d"):format(index, a, b), platform = index, x_from = a, x_to = b}
            row[i], grid.cells[#grid.cells + 1] = cell, cell
        end
    end
    return grid
end

function M.at(grid, platform, x)
    local row = grid and grid[platform]
    if row and x then
        for _, cell in ipairs(row) do
            if x >= cell.x_from and x < cell.x_to then return cell end
        end
    end
end

function M.relation(party, id)
    if not id or id <= 0 then return "unknown" end
    if id == party.character_id then return "self" end
    if party.party_status == "unknown" then return "unknown" end
    for _, member in ipairs(party.party_member_ids or {}) do
        if id == member then return "teammate" end
    end
    return "non_teammate"
end

function M.context(character, scene)
    local context = {other_players = "incomplete", party_relation = "unknown", exp_sharing = "unknown"}
    if not scene or not scene.players or not scene.players_complete or #scene.players > 512 then return context end
    local party, relation = band.party(character)
    for _, player in ipairs(scene.players) do
        if not player.character_id or player.character_id <= 0 then return context end
        local kind = M.relation(party, player.character_id)
        if kind ~= "self" then relation = relation and relation ~= kind and "mixed" or kind end
    end
    context.other_players, context.party_relation = relation and "seen" or "none", relation or "unknown"
    return context
end

-- Only an unbroken, parseable cursor interval can establish zero attacks.
function M.remote(source, map, generation, previous)
    if not source or source.status ~= "ok" or source.map_id ~= map or source.scene_generation ~= generation then return end
    local last = source.last_seq
    if not previous or last < previous or source.first_seq > previous + 1 then return nil, last end
    local events = {}
    for _, event in ipairs(source.events) do
        if event.seq > previous then
            if event.seq ~= previous + #events + 1 or not event.parsed or not event.character_id or not event.age_ms then
                return nil, last
            end
            events[#events + 1] = event
        end
    end
    if previous + #events ~= last then return nil, last end
    return events, last
end

-- Replace a single bounded snapshot. Windows rename cannot overwrite an existing file.
function M.publish(path, payload)
    local body = type(payload) == "string" and payload or mailbox.encode(payload)
    if #body > 512 * 1024 then return false, "map_too_large" end
    local temp = path .. ".tmp"
    local file = io.open(temp, "wb")
    if not file then return false, "map_open_failed" end
    local written = file:write(body)
    if not file:close() or not written then return false, "map_write_failed" end
    if not os.rename(temp, path) and not (os.remove(path) and os.rename(temp, path)) then
        return false, "map_rename_failed"
    end
    return true
end

return M
