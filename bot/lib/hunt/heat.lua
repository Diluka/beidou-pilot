-- One baseline and ten 30s bins. Nothing here selects a target or a route.
local cells = require("lib.hunt.cells")
local mailbox = require("lib.io")
local M = {MIN_MS = 10000, MAX_AGE_MS = 60000}
local BIN, KEEP, GAP = 30000, 10, 2000
local TOPIC = "agent.hunt.heat"
local columns = {"platform", "x_from", "x_to", "exp_ms", "exp_received", "hp_ms", "hp_down", "mob_ms",
    "mob_ms_count", "last_exp_ms", "last_hp_ms", "last_mob_ms", "recent_mob_ms", "recent_mob_ms_count",
    "previous_mob_ms", "previous_mob_ms_count"}

-- The runtime only accepts flat scalar facts of at most 1024 bytes. The wire
-- sample shares the first fourteen columns; the local reader gets both bins.
function M.share(ctx, scene, summary)
    local value = {run_id = scene.run_id, request_id = scene.request_id, character_id = scene.character_id,
        map_id = scene.map_id, generation = scene.generation, terrain_version = scene.terrain_version,
        level = scene.level, party_id = scene.party_id, party_generation = scene.party_generation, scope_seq = scene.scope_seq,
        observed_at = ctx.tick.time, from_ms = summary.from_ms, to_ms = summary.to_ms,
        other_players = summary.other_players, party_relation = summary.party_relation,
        exp_sharing = summary.exp_sharing, cells = ""}
    local limit = 990 - #mailbox.encode(value)
    for i, row in ipairs(summary.cells) do
        if i > 8 then break end
        local packed = table.concat(row, ",") .. ";"
        if #value.cells + #packed > limit then break end
        value.cells = value.cells .. packed
    end
    return ctx.shared.publish(TOPIC, value, 7000, "scene")
end

function M.read(env)
    local fact = env.read(TOPIC)
    if not fact or fact.session_id ~= env.controller or fact.scope ~= "scene" then return end
    local v = fact.value
    if not v.cells then return end
    local summary = {from_ms = v.from_ms, to_ms = v.to_ms, other_players = v.other_players,
        party_relation = v.party_relation, exp_sharing = v.exp_sharing, cells = {}}
    for packed in v.cells:gmatch("([^;]+);") do
        local row, i = {}, 0
        for field in packed:gmatch("[^,]+") do
            i = i + 1
            row[columns[i]] = math.tointeger(field)
        end
        summary.cells[#summary.cells + 1] = row
    end
    return {run_id = v.run_id, request_id = v.request_id, map_id = v.map_id, generation = v.generation,
        level = v.level, party_id = v.party_id, party_generation = v.party_generation, scope_seq = v.scope_seq,
        character_id = v.character_id, terrain_version = v.terrain_version, observed_at = v.observed_at, heat = summary}
end

local profile_fields = {"run", "terrain_version", "level", "job", "weapon", "equipment", "skill_profile",
    "mode", "roster", "party_id", "party_generation", "scope", "zone", "policy", "participant_count"}

local function compatible(profile, point)
    for _, field in ipairs(profile_fields) do if profile[field] ~= point[field] then return false end end
    return true
end

local function bucket(state, index)
    local bins = state.current.bins
    if not bins[index] then bins[index] = {mob_ms = 0, mobs = {}, actors = {}, activity = {}} end
    return bins[index]
end

-- Each effective low-rate interval is one opportunity per remote standing cell,
-- independent of the number of players, attacks or hits in it. Do not assign a
-- delayed broadcast to a player who has moved away or just entered the scene.
local function activity(bin, previous, now, events, dt)
    if not events or not previous.positions then return end
    local covered = {}
    for id, player in pairs(now.positions) do
        local old = previous.positions[id]
        if old and old.cell == player.cell and old.relation == player.relation then
            local relations = covered[player.cell] or {}
            relations[player.relation] = 0
            covered[player.cell] = relations
        end
    end
    for _, event in ipairs(events) do
        local player, old = now.positions[event.character_id], previous.positions[event.character_id]
        if event.age_ms < 0 or event.age_ms > dt or not player or not old
            or player.cell ~= old.cell or player.relation ~= old.relation then
            return -- an unplaceable attack makes this interval incomplete
        end
        covered[player.cell][player.relation] = 1
    end
    for id, relations in pairs(covered) do
        local row = bin.activity[id] or {covered = 0, active = 0, by_relation = {}}
        bin.activity[id] = row
        row.covered, row.last = row.covered + 1, now.at
        local active = 0
        for kind, n in pairs(relations) do
            row.by_relation[kind] = (row.by_relation[kind] or 0) + n
            active = math.max(active, n)
        end
        row.active = row.active + active
    end
end

-- Intervals are cut at bucket boundaries. Snapshot counts describe the left
-- endpoint; discrete deltas are not prorated or attributed to a mob.
local function accumulate(bin, a, b, dt, until_ms)
    if a.counts and b.counts then
        bin.mob_ms, bin.last = bin.mob_ms + dt, until_ms
        for id, n in pairs(a.counts) do bin.mobs[id] = (bin.mobs[id] or 0) + n * dt end
    end
    if not a.actor or a.actor ~= b.actor then return end
    local row = bin.actors[a.actor] or {dwell = 0, hp = 0, hp_ms = 0, exp = 0, exp_ms = 0,
        potions = 0, potions_ms = 0}
    bin.actors[a.actor] = row
    row.dwell, row.last = row.dwell + dt, until_ms
    if a.hp and b.hp then
        row.hp_ms, row.hp_last = row.hp_ms + dt, until_ms
        if until_ms == b.at then row.hp = row.hp + math.max(0, a.hp - b.hp) end
    end
    if a.potions and b.potions then
        row.potions_ms, row.potions_last = row.potions_ms + dt, until_ms
        if until_ms == b.at then row.potions = row.potions + math.max(0, a.potions - b.potions) end
    end
    if a.exp and b.exp and b.exp >= a.exp and a.level and a.level == b.level then
        row.exp_ms, row.exp_last = row.exp_ms + dt, until_ms
        -- HuntSample.reward_exp is on an independent observer clock. Matching
        -- totals do not prove a reward belongs to the same standing interval.
        if until_ms == b.at then row.exp = row.exp + (b.exp - a.exp) end
    end
end

function M.observe(state, point, frame)
    if not frame or point.phase == "paused" or point.positioning then
        if state then state.previous = nil end
        return state
    end
    local t = point.elapsed_ms
    if not state or not compatible(state.profile, point) or t < state.to then
        local profile = {}
        for _, field in ipairs(profile_fields) do profile[field] = point[field] end
        state = {profile = profile, grid = frame.grid, from = t, contexts = {}}
    end
    local context = frame.context
    local key = context.other_players .. ":" .. context.party_relation .. ":" .. context.exp_sharing
    local index = math.max(0, (t - 1) // BIN)
    state.to, state.index = t, index
    state.from = math.max(state.from, (index - KEEP + 1) * BIN)
    for name, group in pairs(state.contexts) do
        for n in pairs(group.bins) do if n <= index - KEEP then group.bins[n] = nil end end
        if not next(group.bins) then state.contexts[name] = nil end
    end
    state.current = state.contexts[key] or {context = context, bins = {}}
    state.contexts[key] = state.current
    local a = state.previous
    local b = {at = t, key = key, actor = frame.actor, counts = frame.counts, hp = point.hp, exp = point.exp,
        level = point.level, potions = point.potions}
    local events
    if frame.remote then
        events, b.seq = cells.remote(frame.remote.source, point.map_id, point.scene_generation, a and a.seq)
        b.positions = frame.remote.positions
    end
    state.previous = b
    if not a or point.gap or a.key ~= key or t <= a.at or t - a.at > GAP then return state end
    local start = a.at
    while start < t do
        local n = start // BIN
        local finish = math.min(t, (n + 1) * BIN)
        accumulate(bucket(state, n), a, b, finish - start, finish)
        start = finish
    end
    activity(bucket(state, index), a, b, events, t - a.at)
    return state
end

local function presence(ms, count, last)
    return {observed_ms = ms, mean_count = ms > 0 and count / ms or nil, last_sample_ms = last}
end

local function project(state, group, cell)
    local id, series = cell.id, {}
    local mob_ms, mass, last_mob = 0, 0, nil
    local dwell, last, hp, hp_ms, hp_last, potions, potions_ms, potions_last = 0, nil, 0, 0, nil, 0, 0, nil
    local exp, exp_ms, exp_last = 0, 0, nil
    local covered, active, relations, attack_last = 0, 0, {}, nil
    for index = state.from // BIN, state.index do
        local bin = group.bins[index]
        local ms, count = bin and bin.mob_ms or 0, bin and bin.mobs[id] or 0
        local entry = presence(ms, count)
        entry.from_ms, entry.to_ms = math.max(state.from, index * BIN), math.min(state.to, (index + 1) * BIN)
        series[#series + 1] = entry
        mob_ms, mass, last_mob = mob_ms + ms, mass + count, bin and bin.last or last_mob
        local row = bin and bin.actors[id]
        if row then
            dwell, last = dwell + row.dwell, row.last
            hp, hp_ms, hp_last = hp + row.hp, hp_ms + row.hp_ms, row.hp_last or hp_last
            potions, potions_ms = potions + row.potions, potions_ms + row.potions_ms
            potions_last = row.potions_last or potions_last
            exp, exp_ms, exp_last = exp + row.exp, exp_ms + row.exp_ms, row.exp_last or exp_last
        end
        local attacks = bin and bin.activity[id]
        if attacks then
            covered, active, attack_last = covered + attacks.covered, active + attacks.active, attacks.last
            for kind, n in pairs(attacks.by_relation) do relations[kind] = (relations[kind] or 0) + n end
        end
    end
    local row = {id = id, platform = cell.platform, x_from = cell.x_from, x_to = cell.x_to,
        player_context = group.context, bins = mailbox.array(series), mob_presence = presence(mob_ms, mass, last_mob)}
    if dwell > 0 then
        row.actor_exposure = {dwell_ms = dwell, last_sample_ms = last,
            hp_down_observed = hp_ms > 0 and {total = hp, observed_ms = hp_ms, last_sample_ms = hp_last} or nil,
            potions_down_observed = potions_ms > 0 and {total = potions, observed_ms = potions_ms,
                last_sample_ms = potions_last} or nil}
    end
    if exp_ms > 0 then
        row.exp_yield = {observed_ms = exp_ms, exp_received = exp, basis = "character_exp_delta",
            by_source = {unknown = exp}, last_sample_ms = exp_last}
    end
    if covered > 0 then
        row.combat_activity = {scope = "remote", covered_bins = covered, active_bins = active,
            active_bins_by_relation = relations, last_sample_ms = attack_last}
    end
    if group ~= state.current or (mob_ms == 0 and dwell == 0) then return row end
    local recent, previous = group.bins[state.index], group.bins[state.index - 1]
    return row, {cell.platform, cell.x_from, cell.x_to, exp_ms, exp, hp_ms, hp, mob_ms, mass,
        exp_last or 0, hp_last or 0, last_mob or 0, recent and recent.mob_ms or 0, recent and recent.mobs[id] or 0,
        previous and previous.mob_ms or 0, previous and previous.mobs[id] or 0}
end

function M.snapshot(state)
    local context = state.current.context
    local map = {from_ms = state.from, to_ms = state.to, last_sample_ms = state.to, bin_ms = BIN, cells = {}}
    local summary = {from_ms = state.from, to_ms = state.to, other_players = context.other_players,
        party_relation = context.party_relation, exp_sharing = context.exp_sharing, cells = {}}
    local function append(group)
        for _, cell in ipairs(state.grid.cells) do
            local row, compact = project(state, group, cell)
            map.cells[#map.cells + 1] = row
            if compact then summary.cells[#summary.cells + 1] = compact end
        end
    end
    append(state.current)
    for _, group in pairs(state.contexts) do
        if group ~= state.current then
            if #map.cells + #state.grid.cells <= 256 then append(group) else map.truncated = true end
        end
    end
    -- Match rotation's two-publication HP floor and two-bin freshness horizon.
    -- A few one-second transit cells must not evict a known high-loss station.
    table.sort(summary.cells, function(a, b)
        local usable_a = a[6] >= M.MIN_MS and state.to - a[11] <= M.MAX_AGE_MS
        local usable_b = b[6] >= M.MIN_MS and state.to - b[11] <= M.MAX_AGE_MS
        if usable_a ~= usable_b then return usable_a end
        if a[11] ~= b[11] then return a[11] > b[11] end
        if a[10] ~= b[10] then return a[10] > b[10] end
        if a[8] ~= b[8] then return a[8] > b[8] end
        if a[1] ~= b[1] then return a[1] < b[1] end
        return a[2] < b[2]
    end)
    for i = #summary.cells, 33, -1 do summary.cells[i] = nil end
    return map, summary
end

-- The repeated, fixed numeric bins dominate encoding time on large maps. Avoid
-- sorting and escaping the same four keys up to 2,560 times per publication.
function M.encode(scene, timestamp, map)
    local header = mailbox.encode({schema = "beidou-hunt-maps/v1", scene = scene, ts_ms = timestamp})
    local rows = {}
    for i, row in ipairs(map.cells) do
        local bins, series = row.bins, {}
        for j, bin in ipairs(bins) do
            series[j] = ('{"from_ms":%d,"to_ms":%d,"observed_ms":%d,"mean_count":%s}'):format(
                bin.from_ms, bin.to_ms, bin.observed_ms, bin.mean_count and ("%.14g"):format(bin.mean_count) or "null")
        end
        row.bins = nil
        rows[i] = mailbox.encode(row):sub(1, -2) .. ',"bins":[' .. table.concat(series, ",") .. "]}"
        row.bins = bins
    end
    local items = map.cells
    map.cells = nil
    local body = mailbox.encode(map)
    map.cells = items
    return header:sub(1, -2) .. ',"heatmap":' .. body:sub(1, -2) .. ',"cells":[' .. table.concat(rows, ",") .. "]}}"
end

return M
