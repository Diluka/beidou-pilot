-- Passive observations owned by this manager, never by the coordinator or browser.
local config = require("lib.config")
local mailbox = require("lib.io")
local observations = require("lib.hunt.observations")
local cells = require("lib.hunt.cells")
local heat = require("lib.hunt.heat")
local M = {}

local LIMIT = 2 * 1024 * 1024

-- No read/modify/write of past rounds on the game thread. A torn final line is
-- ignored by readers; start the next record on a fresh line after a hard exit.
local function append(root, point)
    local line = mailbox.encode(point) .. "\n"
    if #line > 32768 then return false, "record_too_large" end
    local path = root .. "/hunt.jsonl"
    local file = io.open(path, "a+b")
    if not file then return false, "open_failed" end
    local size = file:seek("end")
    if not size then file:close(); return false, "seek_failed" end
    if size + #line + 1 > LIMIT then
        file:close()
        local previous = root .. "/hunt.1.jsonl"
        os.remove(previous)
        if not os.rename(path, previous) then return false, "rotate_failed" end
        file = io.open(path, "ab")
        if not file then return false, "open_failed" end
    elseif size > 0 and (point.seq == 1 or point.gap) then
        if not file:seek("end", -1) then file:close(); return false, "seek_failed" end
        if file:read(1) ~= "\n" then line = "\n" .. line end
        if not file:seek("end") then file:close(); return false, "seek_failed" end
    end
    local written = file:write(line)
    if not file:close() or not written then return false, "write_failed" end
    return true
end

-- Encoding a dense 10-bin map in one callback can cost tens of milliseconds.
-- Drain just 12 immutable cell rows per 10 Hz tick, with no file open between
-- callbacks. A stopped run drops unfinished work rather than blocking handoff.
local function flush_map(ctx, run)
    local pending = run.pending_map
    if not pending then return end
    local rows, chunks = pending.rows, pending.chunks
    for i = #chunks + 1, math.min(#chunks + 12, #rows) do chunks[i] = mailbox.encode(rows[i]) end
    if #chunks < #rows then return end
    run.pending_map = nil
    local ok, why = cells.publish(ctx.state.bot_root .. "/hunt-heat.json", pending.head .. table.concat(chunks, ",") .. "]}}")
    local now = ctx.tick.time
    if not ok and now >= (run.map_error_at or 0) then
        run.map_error_at = now + 60
        mailbox.event(ctx, "hunt/heat_error", {reason = why})
    end
end

local function sample_map(ctx, run, point, frame)
    local now = ctx.tick.time
    local active = frame and point.phase ~= "paused" and not point.positioning
    local before = run.heat
    run.heat = heat.observe(before, point, frame)
    if run.shared_heat and (not active or point.gap or run.heat ~= before or run.heat.previous.key ~= run.shared_heat) then
        ctx.shared.publish("agent.hunt.heat", {inactive = true}, 1, "scene")
        run.shared_heat = nil
    end
    if not active then return end
    local scene = {run_id = run.id, request_id = run.request, character_id = run.actor, map_id = run.map,
        generation = run.scene, terrain_version = point.terrain_version}
    ctx.shared.publish("agent.hunt.scene", {run_id = run.id, request_id = run.request, character_id = run.actor,
        map_id = run.map, generation = run.scene, terrain_version = point.terrain_version,
        start = run.start, observed_at = now, elapsed_ms = point.elapsed_ms}, 2500, "scene")
    if now < (run.heat_at or run.start + 5) then return end
    run.heat_at = now + 5
    local map, summary = heat.snapshot(run.heat)
    scene.level, scene.party_id, scene.party_generation = point.level, point.party_id, point.party_generation
    scene.scope_seq = frame.scope_seq
    if heat.share(ctx, scene, summary) then run.shared_heat = run.heat.previous.key end
    for _, row in ipairs(summary.cells) do row[15], row[16] = nil, nil end
    summary.cells = mailbox.array(summary.cells)
    point.heat = summary
    local rows = map.cells
    map.cells = nil
    local header = mailbox.encode({schema = "beidou-hunt-maps/v1", ts_ms = point.ts_ms, scene = scene})
    local head = header:sub(1, -2) .. ',"heatmap":' .. mailbox.encode(map):sub(1, -2) .. ',"cells":['
    run.pending_map = {head = head, rows = rows, chunks = {}}
end

local function record(ctx, run, point, frame)
    local now = ctx.tick.time
    run.seq = run.seq + 1
    point.schema, point.run, point.seq = 1, run.id, run.seq
    point.ts_ms = os.time() * 1000
    if not point.end_reason then point.wall_precision_ms = 1000 end
    point.elapsed_ms = math.max(0, math.floor((now - run.start) * 1000 + 0.5))
    point.character_id, point.map_id, point.scene_generation = run.actor, run.map, run.scene
    point.gap = run.gap
    if not point.end_reason then sample_map(ctx, run, point, frame) end
    point.mobs, point.platforms = mailbox.array(point.mobs), mailbox.array(point.platforms)
    point.edges = mailbox.array(point.edges)
    return append(ctx.state.bot_root, point)
end

local function update(ctx, manager, world, paused, ending)
    local request, run = manager.active_request, manager.sampling
    local now, actor = ctx.tick.time, world.character
    if not request or request.kind ~= "hunt" then request = nil end
    if run and (not request or request.request_id ~= run.request or request.character_id ~= run.actor
        or request.map_id ~= run.map or request.scene_generation ~= run.scene) then
        local hunt = manager.hunt
        local reason = hunt and hunt.request_id == run.request and hunt.phase == "stopped" and hunt.reason
        manager.sampling = nil
        local ok, why = record(ctx, run, {end_reason = reason or ending or "superseded"})
        if not ok or not request then return ok, why end
        run = nil
    end
    if not request then return true end
    if world.ready and actor and actor.id and actor.id ~= request.character_id then ending = "character_changed" end
    if world.ready and ((world.map_id and world.map_id ~= request.map_id)
        or (world.scene_generation and world.scene_generation ~= request.scene_generation)) then
        ending = "map_changed"
    end
    if ending then
        manager.sampling = nil
        if run then return record(ctx, run, {end_reason = ending}) end
        return true
    end
    if not world.ready or not world.map_id or not world.scene_generation
        or not actor or not actor.id or not actor.hp or actor.hp <= 0 then
        if run then run.gap = true end
        return true
    end
    if not run then
        manager.sample_round = (manager.sample_round or 0) + 1
        run = {id = ctx.tick.script_id .. ":" .. manager.sample_round, request = request.request_id,
            actor = request.character_id, map = request.map_id, scene = request.scene_generation,
            start = now, seq = 0, geometry_at = now}
        manager.sampling = run
    end
    flush_map(ctx, run)
    if run.next_at and now < run.next_at then return true end
    run.next_at = now + 1
    local graph = manager.targets_map == run.map and manager.targets_generation == run.scene and manager.observed_graph
    local point, frame = observations.capture(ctx, manager, world, graph or nil, not not paused, now >= run.geometry_at)
    local ok, why = record(ctx, run, point, frame)
    if ok then
        run.gap = nil
        if point.platforms then run.geometry_at = now + 30 end
    end
    return ok, why
end

function M.step(ctx, manager, world, paused, ending)
    local request, run = manager.active_request, manager.sampling
    if not run and (not request or request.kind ~= "hunt") then return end
    if not config.enabled(ctx.state.bot_root, "metrics") then
        manager.sampling = nil -- 恢复采样时从新轮次开始，不把关闭期间的变化算进来。
        return
    end
    local now = ctx.tick.time
    if run then
        if ctx.tick.overrun or not world.ready or not world.character or not world.character.hp then run.gap = true end
        if not ending and request and request.kind == "hunt" and request.request_id == run.request
            and world.map_id == run.map and world.scene_generation == run.scene and world.character
            and world.character.id == run.actor and now < (run.next_at or 0) and not run.pending_map then return end
    end
    local called, wrote, reason = pcall(update, ctx, manager, world, paused, ending)
    if called and wrote then return end
    if manager.sampling then manager.sampling.gap = true end
    if not manager.sample_error_at or now - manager.sample_error_at >= 60 then
        manager.sample_error_at = now
        mailbox.event(ctx, "hunt/sampling_error", {reason = called and reason or "observation_failed"})
    end
end

return M
