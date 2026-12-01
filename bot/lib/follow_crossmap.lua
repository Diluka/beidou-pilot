local travel = require("lib.travel")
local bot_io = require("lib.io")
local M = {}
local request_sequence = 0
local ABSENCE_DELAY, RESPONSE_TIMEOUT, ARRIVAL_TIMEOUT = 1, 15, 30
-- 跟随时 owner 刚在近处消失，通常是切换地图；只做防抖，不再等 30 秒。
local CLOSE_ABSENCE_DELAY, CLOSE_DISTANCE, CLOSE_SEEN_WINDOW = 0.5, 200, 5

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

-- A generation may disappear while a portal is in flight. Keep only the
-- submitted leg and its arrival evidence, not an old mover or a lookup token.
function M.pause(memory)
    local cross = memory.follow_crossmap
    invalidate(memory.bot_root or "/work/bot", cross)
    local handoff = {target = memory.bot.target, controller = memory.controller, request_id = memory.request_id,
        binding = memory.follow_owner_binding, last_seen = memory.follow_last_seen}
    if not cross or not cross.requested then return handoff end
    local route = cross.travel
    if route and route.generation and (route.portal_wait or route.rope_portal_armed) then
        local leg = route.alternate or route.legs[route.index]
        local next_index = leg.next_index or route.index + 1
        local expected = route.legs[next_index] and route.legs[next_index].map or route.goal
        handoff.portal = {source = leg.map, expected = expected, generation = route.generation,
            deadline = (route.portal_wait or route.started) + 3}
        cross.travel = {legs = route.legs, goal = route.goal, index = route.index, alternate = route.alternate,
            generation = route.generation, portal_wait = route.portal_wait, portal_origin = route.portal_origin,
            rope_portal_armed = route.rope_portal_armed}
    elseif not cross.arrived_at then
        cross.travel, cross.failed = nil, cross.failed or "follow_interrupted"
    end
    handoff.cross = cross
    return handoff
end

function M.resume(memory, handoff, world, now)
    if handoff.target ~= memory.bot.target or handoff.controller ~= memory.controller
        or handoff.request_id ~= memory.request_id then return true end
    local portal = handoff.portal
    local cross = handoff.cross
    if portal then
        if world.scene_generation == portal.generation and world.map_id == portal.source and now < portal.deadline then
            return false
        end
        if world.scene_generation == portal.generation or world.map_id ~= portal.expected then
            cross.travel, cross.failed = nil, "portal_result_unconfirmed"
        end
    end
    memory.follow_crossmap_initialized = true
    memory.follow_crossmap, memory.follow_owner_binding, memory.follow_last_seen = cross, handoff.binding, handoff.last_seen
    if cross and cross.failed then memory.bot.last_error = "follow_find_" .. cross.failed end
    return true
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
    if world and world.owner and world.owner.present == true and bot.mode == "follow" then
        local distance = world.owner.distance
        memory.follow_last_seen = {
            target = bot.target,
            at = ctx.tick.time,
            map_id = world.map_id,
            distance = type(distance) == "number" and distance or nil,
        }
    end
    local config = bot.config or {}
    local owner_id = config.owner_character_id
    local configured_name = config.owner_name
    local ownerless = (configured_name == nil or configured_name == "")
        and (owner_id == nil or owner_id <= 0)
    local owner_name = (configured_name ~= nil and configured_name ~= "") and configured_name
        or (ownerless and bot.target or nil)
    local eligible = not memory.quick_move and bot.mode == "follow" and owner_name ~= nil and owner_name ~= ""
        and (bot.target == owner_name or (owner_id and owner_id > 0 and bot.target == tostring(owner_id)))
    local cross = memory.follow_crossmap
    local binding = memory.follow_owner_binding
    local identity_mismatch = false
    if not eligible or memory.follow_crossmap_defer or (binding and
        (binding.target ~= bot.target or binding.name ~= owner_name or binding.id ~= owner_id)) then
        memory.follow_owner_binding, binding = nil, nil
    end
    if eligible and not memory.follow_crossmap_defer and owner_id and owner_id > 0 then
        local scene = ctx.game.scene
        if world.ready and scene and scene.players_complete == true and type(scene.players) == "table" then
            for _, player in ipairs(scene.players) do
                local player_id = player.character_id or player.id
                if player_id == owner_id and player.name == owner_name then
                    binding = {target = bot.target, name = owner_name, id = owner_id}
                    memory.follow_owner_binding = binding
                    identity_mismatch = false
                    break
                elseif player_id == owner_id or player.name == owner_name then
                    binding, memory.follow_owner_binding = nil, nil
                    identity_mismatch = true
                end
            end
        end
    end
    if identity_mismatch then
        if cross and cross.travel then travel.stop(cross.travel, ctx) end
        invalidate(root, cross)
        if memory.mover then require("lib.move").stop(memory.mover) end
        ctx.game.player.stop("owned")
        memory.path_target = nil
        memory.follow_crossmap = {target = bot.target, name = owner_name, owner_id = owner_id, failed = "owner_identity_unverified"}
        if bot.last_error ~= "follow_find_owner_identity_unverified" then
            bot.last_error = "follow_find_owner_identity_unverified"
            bot_io.event(ctx, "follow/find", {status = "owner_identity_unverified", target = bot.target})
            memory.force_publish = true
        end
        return true
    end
    if memory.follow_crossmap_defer or not eligible or (cross and
        (cross.target ~= bot.target or cross.name ~= owner_name or cross.owner_id ~= owner_id))
        or (world.owner and world.owner.present) then
        if cross and cross.travel then travel.stop(cross.travel, ctx) end
        if world.owner and world.owner.present and bot.last_error
            and bot.last_error:match("^follow_find_") then bot.last_error = nil end
        invalidate(root, cross)
        memory.follow_crossmap, memory.follow_crossmap_defer = nil, nil
        return false
    end
    if not world.ready or not world.map_id or not world.owner or world.owner.present ~= false then
        if cross and cross.travel then ctx.game.player.stop("owned"); return true end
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
        ctx.game.player.stop("owned")
        memory.path_target = nil
        local delay = ABSENCE_DELAY
        local seen = memory.follow_last_seen
        if seen and seen.target == bot.target and type(seen.at) == "number"
            and now - seen.at <= CLOSE_SEEN_WINDOW and type(seen.distance) == "number"
            and seen.distance <= CLOSE_DISTANCE then
            delay = CLOSE_ABSENCE_DELAY
        end
        cross = {target = bot.target, name = owner_name, owner_id = owner_id, absent_since = now,
            absence_delay = delay}
        memory.follow_crossmap = cross
    end
    local function fail(reason)
        cross.failed = reason
        invalidate(root, cross)
        bot.last_error = "follow_find_" .. reason
        bot_io.event(ctx, "follow/find", {status = reason, target = cross.target})
        memory.force_publish = true
    end
    if owner_id and owner_id > 0 and not binding and not cross.failed then
        if cross.travel then travel.stop(cross.travel, ctx); cross.travel = nil end
        fail("owner_identity_unverified")
    end
    if not cross.requested and not cross.failed
        and now - cross.absent_since >= (cross.absence_delay or ABSENCE_DELAY) then
        cross.requested, cross.map_id, cross.requested_at = true, world.map_id, now
        -- script_id uniquely identifies this runtime session; hex encoding is injective.
        local session = ctx.tick.script_id
        if type(session) ~= "string" or session == "" then
            fail("session_unavailable")
        else
            request_sequence = request_sequence + 1
            cross.id = session:gsub(".", function(c) return string.format("%02x", c:byte()) end) .. "_" .. request_sequence
            local content = "id=" .. cross.id .. "\ntarget=" .. cross.name .. "\n"
            if #cross.id > 128 or #cross.name > 64 or cross.name:find("[%z\1-\31\127]")
                or not publish(root .. "/follow-find.active", content)
                or not publish(root .. "/follow-find.request", content) then
                fail("request_write_failed")
            else
                bot_io.event(ctx, "follow/find", {status = "requested", target = cross.target, id = cross.id})
            end
        end
    end
    if cross.requested and not cross.failed and not cross.travel and not cross.arrived_at
        and now - cross.requested_at >= RESPONSE_TIMEOUT then
        fail("response_timeout")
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
            if result.id == cross.id and result.target == cross.name then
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
                        ctx.game.player.stop("owned")
                        memory.path_target = nil
                        cross.travel = travel.new(legs, goal)
                        bot_io.event(ctx, "follow/find", {status = "travel_started", target = cross.target, goal = goal})
                    end
                else
                    fail(result.status or "invalid_result")
                end
            end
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
