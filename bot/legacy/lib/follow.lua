local M = {}
local terrain = require("lib.terrain")

local FOLLOW_DISTANCE = 80
local STOP_DISTANCE = 40
local EVENT_INTERVAL = 30

local function wait(reason)
    return {kind = "wait", reason = reason}
end

local function wait_for_absent_owner(ctx)
    local state = ctx.state
    local now = ctx.tick.time
    state.follow_owner_absent_since = state.follow_owner_absent_since or now
    local last_event = state.follow_owner_absent_event_at
    if now - state.follow_owner_absent_since >= EVENT_INTERVAL
        and (last_event == nil or now - last_event >= EVENT_INTERVAL) then
        require("lib.io").event(ctx, "owner_absent", {reason = "owner_absent"})
        state.follow_owner_absent_event_at = now
    end
    return wait("owner_absent")
end

function M.update(ctx, world)
    local owner = world and world.owner
    if type(owner) ~= "table" or owner.present == false then return wait_for_absent_owner(ctx) end

    local scene = ctx.game.scene
    local players = scene and scene.players
    local matched_owner
    if type(players) == "table" then
        for _, player in ipairs(players) do
            local owner_id, player_id = owner.character_id, player.character_id
            local has_owner_id = owner_id ~= nil and owner_id ~= ""
            local has_player_id = player_id ~= nil and player_id ~= ""
            if has_owner_id and has_player_id then
                if owner_id == player_id then
                    matched_owner = player
                    break
                end
            elseif owner.name ~= nil and owner.name ~= "" and player.name == owner.name then
                matched_owner = player
                break
            end
        end
    end
    if not matched_owner then return wait_for_absent_owner(ctx) end

    ctx.state.follow_owner_absent_since = nil
    ctx.state.follow_owner_absent_event_at = nil
    local velocity = matched_owner.velocity
    local velocity_y = type(velocity) == "table" and velocity.y or nil
    if (type(velocity_y) == "number" and math.abs(velocity_y) > 10)
        or matched_owner.on_ground == false then
        return wait("owner_airborne")
    end
    local character = world.character
    if type(matched_owner.x) ~= "number" or type(matched_owner.y) ~= "number"
        or type(character) ~= "table" or type(character.x) ~= "number" then
        return wait("owner_absent")
    end
    local target_platform=owner.platform
    local graph=ctx.state.graph
    if graph and graph.model then
        local resolved,match=terrain.platform_at(graph,matched_owner.x,matched_owner.y,
            graph.model.stand_height,true)
        local candidates=match and match.candidates
        if not resolved or candidates and candidates[2]
            and math.abs(candidates[1].distance-candidates[2].distance)<0.001 then
            return wait("target_platform_unknown")
        end
        target_platform=resolved
    elseif target_platform==nil then
        return wait("owner_platform_unknown")
    end

    local unreachable = ctx.state.follow_unreachable
    if unreachable then
        if unreachable.from == character.platform and unreachable.to == target_platform then
            local now = ctx.tick.time
            local last_event = ctx.state.follow_unreachable_event_at
            if last_event == nil or now - last_event >= EVENT_INTERVAL then
                require("lib.io").event(ctx, "follow/wait", {reason = "owner_platform_unreachable",
                    from = unreachable.from, to = unreachable.to, scene_generation = world.scene_generation})
                ctx.state.follow_unreachable_event_at = now
            end
            return wait("owner_platform_unreachable")
        end
        ctx.state.follow_unreachable = nil
    end

    local config = ctx.state.bot and ctx.state.bot.config or {}
    local follow_distance = config.follow_distance or FOLLOW_DISTANCE
    local stop_distance = config.stop_distance or STOP_DISTANCE
    local dx, dy = matched_owner.x - character.x, matched_owner.y - character.y
    local distance = math.sqrt(dx * dx + dy * dy)
    if distance < stop_distance then return wait("close_enough") end
    if distance <= follow_distance then return wait("deadband") end
    return {
        kind = "move",
        x = matched_owner.x,
        y = matched_owner.y,
        platform = target_platform,
        stop_distance = stop_distance,
    }
end

return M
