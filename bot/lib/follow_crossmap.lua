local travel = require("lib.travel")
local bot_io = require("lib.io")
local M = {}
local request_sequence = 0

-- The bridge owns the result and route files; the bot owns the request file.
function M.step(ctx, world)
    local memory, bot = ctx.state, ctx.state.bot
    local owner_name = (bot.config or {}).owner_name
    local eligible = bot.mode == "follow" and owner_name and owner_name ~= "" and bot.target == owner_name
    local cross = memory.follow_crossmap
    if memory.follow_crossmap_defer or not eligible or (cross and cross.target ~= bot.target)
        or (world.owner and world.owner.present) then
        if cross then
            if cross.travel then travel.stop(cross.travel, ctx) end
            if cross.id then
                local path = (memory.bot_root or "/work/bot") .. "/follow-find.request"
                local file = io.open(path, "r")
                if file then
                    local id = file:read("*l")
                    file:close()
                    if id == "id=" .. cross.id then os.remove(path) end
                end
            end
        end
        memory.follow_crossmap, memory.follow_crossmap_defer = nil, nil
        return false
    end
    if not world.ready or not world.map_id or not world.owner or world.owner.present ~= false then
        if cross and cross.travel then ctx.game.player.stop(); return true end
        if cross and not cross.requested then memory.follow_crossmap = nil end
        return false
    end
    local now = ctx.tick.time
    if not cross then
        cross = {target = bot.target, absent_since = now}
        memory.follow_crossmap = cross
    end
    local root = memory.bot_root or "/work/bot"
    if not cross.requested and now - cross.absent_since >= 30 then
        cross.requested = true
        cross.map_id = world.map_id
        request_sequence = request_sequence + 1
        cross.id = tostring(ctx.tick.script_id or "bot"):gsub("[^%w_-]", "_") .. "_" .. tostring(os.time()) .. "_" .. tostring(request_sequence)
        local temp, path = root .. "/follow-find.request.tmp", root .. "/follow-find.request"
        local file = io.open(temp, "w")
        local ok
        if file then
            ok = file:write("id=", cross.id, "\ntarget=", cross.target, "\n")
            ok = file:close() and ok
            if ok then ok = os.rename(temp, path) end
        end
        if not ok then
            cross.failed = "request_write_failed"
            bot.last_error = "follow_find_" .. cross.failed
            memory.force_publish = true
        end
        bot_io.event(ctx, "follow/find", {status = cross.failed or "requested", target = cross.target, id = cross.id})
    end
    if cross.requested and not cross.failed and not cross.travel then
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
                if world.map_id ~= cross.map_id then
                    cross.failed = "start_map_changed"
                elseif result.status == "route_ready" then
                    local legs, goal = travel.load_route(root .. "/route.follow.json")
                    if not legs or legs[1].map ~= cross.map_id or tonumber(result.from) ~= cross.map_id
                        or tonumber(result.goal) ~= goal then
                        cross.failed = "route_unavailable"
                    else
                        if memory.mover then require("lib.move").stop(memory.mover) end
                        ctx.game.player.stop()
                        memory.path_target = nil
                        cross.travel = travel.new(legs, goal)
                        bot_io.event(ctx, "follow/find", {status = "travel_started", target = cross.target, goal = goal})
                    end
                else
                    cross.failed = result.status or "invalid_result"
                end
                if cross.failed then
                    bot.last_error = "follow_find_" .. cross.failed
                    bot_io.event(ctx, "follow/find", {status = cross.failed, target = cross.target})
                    memory.force_publish = true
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
            cross.failed = status == "failed" and (reason or "travel_failed")
                or (world.map_id ~= goal and "destination_unconfirmed" or "arrived")
            if cross.failed ~= "arrived" then bot.last_error = "follow_find_" .. cross.failed end
            bot_io.event(ctx, "follow/find", {status = cross.failed, target = cross.target, goal = goal})
            memory.force_publish = true
        end
        return true
    end
    return false
end

return M
