-- 每份观察只描述一个来源的当前可见列表。对象号不跨端、不跨帧；热力时间桶不回填现场。
local cells = require("lib.hunt.cells")
local M = {}

local function capture(world, graph, terrain)
    local mobs, actor = world.mobs, world.character
    if not mobs or #mobs > 512 or #graph.platforms > 256 then return end
    local cost = 0
    for _, p in ipairs(graph.platforms) do cost = cost + 1 + #p.segments // 4 end
    if (#mobs + 1) * cost > 65536 then return end
    local platform
    if actor.on_ground and not actor.on_rope then
        platform = cells.platform_at(graph, actor.x, actor.y, graph.model.stand_height)
    end
    local complete = world.monsters_complete == true
    local rows, seen, groups = {}, {}, {}
    for _, mob in ipairs(mobs) do
        if mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0) then
            local id, kind = mob.object_id, mob.template_id
            if mob.active ~= true or not id or id <= 0 or not kind or kind <= 0 or kind > 9999999 then
                complete = false
            else
                local layer = 0
                if mob.can_fly == true then
                    layer = -1
                elseif mob.can_fly == false and mob.x and mob.y then
                    layer = cells.platform_at(graph, mob.x, mob.y, 12) or 0
                end
                local key = layer .. ":" .. kind
                if seen[id] and seen[id] ~= key then return end
                if not seen[id] then
                    seen[id] = key
                    if not groups[key] then
                        if #rows == 96 then return end
                        groups[key] = {layer, kind, 0}
                        rows[#rows + 1] = groups[key]
                    end
                    groups[key][3] = groups[key][3] + 1
                end
            end
        end
    end
    return {terrain = terrain, complete = complete, platform = platform or 0, rows = rows}, seen
end

-- 两份文件独立原子替换。只有 B1 本拍仍认可、同一 ACK、同一来源样本才可拼接。
local function peers(ctx, world, sample, root, report, limit)
    if not report.peers then return end
    local file = io.open(root .. "/battlefield.conf", "rb")
    if not file then return end
    local text = file:read(16385)
    file:close()
    if not text or #text > 16384 or text:sub(-1) ~= "\n" then return end
    local lines = text:gmatch("([^\n]*)\n")
    if lines() ~= table.concat({"v1", ctx.tick.script_id, sample.character_id, world.map_id, world.scene_generation,
        sample.party_id, sample.party_generation, report.sample_seq, report.expires_ms}, " ") then return end
    local result = {}
    for line in lines do
        local id, session, scene, party, seq, stamp, expiry, terrain, full, platform, data = line:match(
            "^field (%d+) (%S+) (%d+) (%d+) (%d+) (%d+) (%d+) (%S+) ([01]) (%d+) (%S+)$")
        local p = report.peers[id]
        if not p or not p.sequence or result[id] or session ~= p.session_id or tonumber(scene) ~= p.scene_generation
            or tonumber(party) ~= p.party_generation or tonumber(seq) ~= p.sequence or tonumber(stamp) ~= p.observed_ms
            or math.min(tonumber(expiry), report.expires_ms) ~= p.expires_ms or terrain ~= sample.terrain_version
            or tonumber(platform) > limit then return end
        local rows, seen, total = {}, {}, 0
        if data ~= "-" then
            for row in (data .. ";"):gmatch("([^;]*);") do
                local a, b, n = row:match("^(%-?%d+),(%d+),(%d+)$")
                a, b, n = tonumber(a), tonumber(b), tonumber(n)
                if not a or a < -1 or a > limit or b < 1 or b > 9999999 or n < 1 or n > 512 - total or #rows == 96 then return end
                local key = a .. ":" .. b
                if seen[key] then return end
                seen[key], total = true, total + n
                rows[#rows + 1] = {a, b, n}
            end
        end
        result[id] = {session_id = session, scene_generation = p.scene_generation, party_generation = p.party_generation,
            sequence = p.sequence, observed_ms = p.observed_ms, expires_ms = p.expires_ms, activity = p.activity,
            platform = tonumber(platform), complete = full == "1", rows = rows}
    end
    return result
end

-- 同端相邻观察的区域净变化。缺样、未知归层和不连续序号都不能产生消失或空场证据。
local function totals(source)
    local layers = {}
    for _, row in ipairs(source.rows) do
        local key = tostring(row[1])
        layers[key] = (layers[key] or 0) + row[3]
    end
    return layers
end

function M.observe(ctx, world, sample, root, report, graph, wall)
    local state, now = ctx.state, ctx.tick.time
    local before = state.field_previous
    state.field_previous = nil
    if not graph or not sample.terrain_version or not world.ready or not world.character then return end
    local own, seen = capture(world, graph, sample.terrain_version)
    if not own then return end
    local key = table.concat({ctx.tick.script_id, sample.character_id, world.map_id, world.scene_generation,
        sample.party_id, sample.party_generation, sample.terrain_version, sample.request_id or "-"}, ":")
    if not before or before.key ~= key or now - before.time > 2 or ctx.tick.overrun then before = nil end
    local local_id = tostring(sample.character_id)
    local sources = peers(ctx, world, sample, root, report, #graph.platforms) or {}
    local stamp = os.time() * 1000
    sources[local_id] = {session_id = ctx.tick.script_id, scene_generation = world.scene_generation,
        party_generation = sample.party_generation, sequence = sample.sample_seq, observed_ms = stamp,
        expires_ms = stamp + 2500, activity = state.support_activity, platform = own.platform,
        complete = own.complete, rows = own.rows}
    local current = {key = key, time = now, sources = {}, seen = seen}
    local layers = {}
    for id, source in pairs(sources) do
        local last = before and before.sources[id]
        if last and (last.session_id ~= source.session_id or last.scene_generation ~= source.scene_generation
            or last.party_generation ~= source.party_generation) then last = nil end
        if last and (source.sequence < last.sequence or source.observed_ms < last.observed_ms
            or source.sequence == last.sequence and source.observed_ms ~= last.observed_ms) then
            current.sources[id] = last
            sources[id] = nil
        else
            local counts = totals(source)
            local known = source.complete and not counts["0"]
            source.counts, source.located = counts, not counts["0"]
            if last and last.complete and not last.counts["0"] and known and source.sequence == last.sequence + 1
                and source.observed_ms - last.observed_ms <= 2000 then
                local change = {}
                for layer, n in pairs(counts) do change[layer] = n - (last.counts[layer] or 0) end
                for layer, n in pairs(last.counts) do if not counts[layer] then change[layer] = -n end end
                source.change = {from_sequence = last.sequence, from_ms = last.observed_ms, net_visible = change}
                if id == local_id then
                    -- 仅在本端相邻完整列表比较可见键。同号同模板重入不可判别；不把离开算成击杀。
                    local added, lost = {}, {}
                    for object, group in pairs(seen) do
                        if before.seen[object] ~= group then added[group] = (added[group] or 0) + 1 end
                    end
                    for object, group in pairs(before.seen) do
                        if seen[object] ~= group then lost[group] = (lost[group] or 0) + 1 end
                    end
                    source.change.entered, source.change.left = added, lost
                end
            end
            for layer in pairs(counts) do layers[layer] = {} end
            current.sources[id] = source
        end
    end
    -- 同层保留各端差异。完整优先、同级本端优先，绝不把多个端看到的怪数相加。
    for layer, region in pairs(layers) do
        local best
        for id, source in pairs(sources) do
            local complete = source.complete and source.located
            local n = source.counts[layer] or (complete and 0 or nil)
            if n then
                region.min, region.max = math.min(region.min or n, n), math.max(region.max or n, n)
                local rank = (complete and 2 or 0) + (id == local_id and 1 or 0)
                if not best or rank > best or rank == best and id < region.source then
                    best, region.source, region.visible, region.complete = rank, id, n, complete
                end
            end
        end
        region.disputed = region.min ~= region.max
    end
    state.field_previous = current
    return own, {terrain = own.terrain, checked_ms = wall, sources = sources, regions = layers}
end

return M
