local travel = require("lib.travel")
local bot_io = require("lib.io")
local M = {}
local request_sequence = 0
local ABSENCE_DELAY, RESPONSE_TIMEOUT, ARRIVAL_TIMEOUT = 30, 15, 30

local function publish(path, content)
    local temporary = path .. ".tmp"
    local file = io.open(temporary, "w")
    if not file then return false end
    local written = file:write(content)
    local closed = file:close()
    if not written or not closed then return false end
    -- The bridge must never see partial content. The previous token is already invalidated.
    os.remove(path)
    return os.rename(temporary, path) and true or false
end

local function invalidate(root, cross)
    if not cross or not cross.id then return end
    for _, name in ipairs({"follow-find.active", "follow-find.request"}) do
        local path = root .. "/" .. name
        local file = io.open(path, "r")
        if file then
            local id = file:read("*l")
            file:close()
            if id == "id=" .. cross.id then os.remove(path) end
        end
    end
end

function M.step(ctx, world)
    local memory, bot = ctx.state, ctx.state.bot
    local root = memory.bot_root or "/work/bot"
    if not memory.follow_crossmap_initialized then
        -- A new Lua session must not leave a previous session's authorization alive.
        for _, name in ipairs({"follow-find.active", "follow-find.request", "follow-find.result"}) do
            os.remove(root .. "/" .. name)
        end
        memory.follow_crossmap_initialized = true
    end
    local owner_name = (bot.config or {}).owner_name
    local eligible = bot.mode == "follow" and owner_name and owner_name ~= "" and bot.target == owner_name
    local cross = memory.follow_crossmap
    if memory.follow_crossmap_defer or not eligible or (cross and cross.target ~= bot.target)
        or (world.owner and world.owner.present) then
        if cross and cross.travel then travel.stop(cross.travel, ctx) end
        if world.owner and world.owner.present and bot.last_error
            and bot.last_error:match("^follow_find_") then bot.last_error = nil end
        invalidate(root, cross)
        memory.follow_crossmap, memory.follow_crossmap_defer = nil, nil
        return false
    end
    if not world.ready or not world.map_id or not world.owner or world.owner.present ~= false then
        if cross and cross.travel then ctx.game.player.stop(); return true end
        if cross and not cross.requested then
            memory.follow_crossmap = nil
        elseif cross and not cross.failed then
            local reason = cross.arrived_at and ctx.tick.time - cross.arrived_at >= ARRIVAL_TIMEOUT and "owner_not_found"
                or (not cross.arrived_at and ctx.tick.time - cross.requested_at >= RESPONSE_TIMEOUT and "response_timeout")
            if reason then
                cross.failed = reason
                invalidate(root, cross)
                bot.last_error = "follow_find_" .. reason
                bot_io.event(ctx, "follow/find", {status = reason, target = cross.target})
                memory.force_publish = true
            end
        end
        return false
    end
    local now = ctx.tick.time
    if not cross then
        if memory.mover then require("lib.move").stop(memory.mover) end
        ctx.game.player.stop()
        memory.path_target = nil
        cross = {target = bot.target, absent_since = now}
        memory.follow_crossmap = cross
    end
    local function fail(reason)
        cross.failed = reason
        invalidate(root, cross)
        bot.last_error = "follow_find_" .. reason
        bot_io.event(ctx, "follow/find", {status = reason, target = cross.target})
        memory.force_publish = true
    end
    if not cross.requested and now - cross.absent_since >= ABSENCE_DELAY then
        cross.requested, cross.map_id, cross.requested_at = true, world.map_id, now
        -- script_id uniquely identifies this runtime session; hex encoding is injective.
        local session = ctx.tick.script_id
        if type(session) ~= "string" or session == "" then
            fail("session_unavailable")
        else
            request_sequence = request_sequence + 1
            cross.id = session:gsub(".", function(c) return string.format("%02x", c:byte()) end) .. "_" .. request_sequence
            local content = "id=" .. cross.id .. "\ntarget=" .. cross.target .. "\n"
            if #cross.id > 128 or #cross.target > 64 or cross.target:find("[%z\1-\31\127]")
                or not publish(root .. "/follow-find.active", content)
                or not publish(root .. "/follow-find.request", content) then
                fail("request_write_failed")
            else
                bot_io.event(ctx, "follow/find", {status = "requested", target = cross.target, id = cross.id})
            end
        end
    end
    if cross.requested and not cross.failed and not cross.travel and not cross.arrived_at then
        local path = root .. "/follow-find.result"
        local file = io.open(path, "r")
        if file then
            local result = {}
            for line in file:lines() do
                local key, value = line:match("^([%w_]+)=(.*)$")
                if key then result[key] = value end
            end
            file:close()
            if result.id == cross.id and result.target == cross.target then
                os.remove(path)
                invalidate(root, cross)
                if world.map_id ~= cross.map_id then
                    fail("start_map_changed")
                elseif result.status == "route_ready" then
                    local route_path = root .. "/route.follow.json"
                    local route_file = io.open(route_path, "r")
                    local text = route_file and route_file:read("*a") or ""
                    if route_file then route_file:close() end
                    local route_id = text:match('"request_id"%s*:%s*"([%w_-]+)"')
                    local legs, goal = travel.load_route(route_path)
                    if route_id ~= cross.id or not legs or legs[1].map ~= cross.map_id
                        or tonumber(result.from) ~= cross.map_id or tonumber(result.goal) ~= goal then
                        fail("route_unavailable")
                    else
                        if memory.mover then require("lib.move").stop(memory.mover) end
                        ctx.game.player.stop()
                        memory.path_target = nil
                        cross.travel = travel.new(legs, goal)
                        bot_io.event(ctx, "follow/find", {status = "travel_started", target = cross.target, goal = goal})
                    end
                else
                    fail(result.status or "invalid_result")
                end
            end
        end
        if not cross.failed and not cross.travel and now - cross.requested_at >= RESPONSE_TIMEOUT then
            fail("response_timeout")
        end
    end
    if cross.travel then
        local status, reason = travel.step(cross.travel, ctx, world)
        if status == "done" or status == "failed" then
            local goal = cross.travel.goal
            travel.stop(cross.travel, ctx)
            cross.travel = nil
            if status == "failed" then
                fail(reason or "travel_failed")
            elseif world.map_id ~= goal then
                fail("destination_unconfirmed")
            else
                cross.arrived_at = now
                bot_io.event(ctx, "follow/find", {status = "arrived", target = cross.target, goal = goal})
                memory.force_publish = true
            end
        end
        return true
    end
    if cross.arrived_at and now - cross.arrived_at >= ARRIVAL_TIMEOUT and not cross.failed then
        fail("owner_not_found")
    end
    return false
end

return M
