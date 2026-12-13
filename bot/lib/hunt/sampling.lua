-- Passive observations owned by this manager, never by the coordinator or browser.
local config = require("lib.config")
local defaults = require("defaults")
local mailbox = require("lib.io")
local observations = require("lib.hunt.observations")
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

local function record(ctx, run, point)
    local now = ctx.tick.time
    run.seq = run.seq + 1
    point.schema, point.run, point.seq = 1, run.id, run.seq
    point.ts_ms = os.time() * 1000
    point.elapsed_ms = math.max(0, math.floor((now - run.start) * 1000 + 0.5))
    point.character_id, point.map_id, point.scene_generation = run.actor, run.map, run.scene
    point.gap = run.gap
    point.mobs, point.platforms = mailbox.array(point.mobs), mailbox.array(point.platforms)
    return append(ctx.state.bot_root, point)
end

local function update(ctx, manager, world, paused, ending)
    if manager.metrics_enabled == nil then
        manager.metrics_enabled = config.flag(ctx.state.bot_root, "metrics_enabled", defaults.metrics_enabled) ~= 0
    end
    if not manager.metrics_enabled then return true end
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
    run.next_at = now + 1
    local graph = manager.targets_map == run.map and manager.targets_generation == run.scene and manager.observed_graph
    local point = observations.capture(ctx, manager, world, graph or nil, not not paused, now >= run.geometry_at)
    local ok, why = record(ctx, run, point)
    if ok then
        run.gap = nil
        if point.platforms then run.geometry_at = now + 30 end
    end
    return ok, why
end

function M.step(ctx, manager, world, paused, ending)
    local request, run = manager.active_request, manager.sampling
    if not run and (not request or request.kind ~= "hunt") then return end
    if manager.metrics_enabled == false then return end
    local now = ctx.tick.time
    if run then
        if ctx.tick.overrun or not world.ready or not world.character or not world.character.hp then run.gap = true end
        if not ending and request and request.kind == "hunt" and request.request_id == run.request
            and world.map_id == run.map and world.scene_generation == run.scene and world.character
            and world.character.id == run.actor and now < (run.next_at or 0) then return end
    end
    local called, wrote, reason = pcall(update, ctx, manager, world, paused, ending)
    if called and wrote then return end
    if manager.sampling then manager.sampling.gap = true end
    if manager.metrics_enabled == nil then manager.metrics_enabled = false end
    if not manager.sample_error_at or now - manager.sample_error_at >= 60 then
        manager.sample_error_at = now
        mailbox.event(ctx, "hunt/sampling_error", {reason = called and reason or "observation_failed"})
    end
end

return M
