local move = require("lib.move")
local combat = require("legacy.lib.combat")
local loot = require("legacy.lib.loot")
local hunt = require("legacy.lib.hunt")
local io_module = require("lib.io")
local defaults = require("defaults")

local M = {}
function M.step(context, world, ensure_mover, abort_sweep, cancel_combat, metric_call)
    local memory = context.state
    local bot = memory.bot
    local character = world.character
    local generation = world.scene_generation
    local now = context.tick.time
    local heat_target_id
    local function loot_step(drop, mover)
        local edge = mover.edges and mover.edges[mover.index or 1]
        local key = edge and edge.from and edge.to and tostring(edge.from) .. ":" .. tostring(edge.to)
        local was_blocked = key and memory.blocked and memory.blocked[key]
        local status, reason = loot.step(context, world, drop, mover)
        if not key then
            edge = mover.edges and mover.edges[mover.index or 1]
            key = edge and edge.from and edge.to and tostring(edge.from) .. ":" .. tostring(edge.to)
        end
        if status == "failed" and key and not was_blocked and memory.blocked
            and (reason == "landing_mismatch" or reason == "timeout" or reason == "no_progress"
                or reason == "rope_mismatch") then
            memory.blocked[key] = nil
        end
        return status, reason
    end

    local star_jump = memory.hunt_action == "combat" and memory.combat and memory.combat.star_jump
    -- Keep navigation edges intact in flight. Combat-owned jumps must get the airborne tick.
    if character.on_ground == false and memory.mover and memory.hunt_action and not star_jump then
        if memory.mover.status == "running" then
            if memory.combat and memory.combat.pulse_at then
                context.game.player.skill(nil)
                memory.combat.pulse_at = nil
            end
            move.step(memory.mover, context, world)
        elseif memory.hunt_action == "combat" then
            cancel_combat()
        end
        return nil
    end
    if character.on_ground and memory.mover and memory.mover.status == "failed" then
        if memory.hunt_action == "patrol" then
            hunt.step(context, world, memory.graph, memory.mover)
            return nil
        elseif memory.hunt_action == "loot" and memory.hunt_drop then
            loot_step(memory.hunt_drop, memory.mover)
            memory.hunt_drop = nil
            return nil
        end
    end
    local scope = tostring(world.map_id) .. ":" .. tostring(generation)
    if memory.hunt_blocked_scope ~= scope then
        memory.blocked, memory.hunt_failures, memory.hunt_blocked_scope = nil, nil, scope
        memory.hunt_last_platform, memory.hunt_idle = nil, nil
    end
    if character.on_ground and character.platform then
        local edge = memory.mover and memory.mover.status == "running" and memory.mover.edges
            and memory.mover.edges[memory.mover.index or 1]
        local expected_landing = edge and edge.to == character.platform
            and (memory.hunt_action == "patrol" or memory.hunt_action == "combat"
                and memory.combat and (memory.combat.moving == "perch" or memory.combat.moving == "cross_platform"))
        if memory.hunt_last_platform and memory.hunt_last_platform ~= character.platform and not expected_landing then
            abort_sweep()
            if memory.mover and memory.mover.status == "running" then move.stop(memory.mover) end
            io_module.event(context, "hunt/recover", {reason = "platform_changed",
                from = memory.hunt_last_platform, to = character.platform})
            memory.hunt_patrol, memory.hunt_failures, memory.hunt_action, memory.hunt_drop = nil, 0, nil, nil
            memory.hunt_idle = nil
        end
        memory.hunt_last_platform = character.platform
    end
    local local_only = (memory.hunt_failures or 0) >= 3
        or memory.hunt_patrol and memory.hunt_patrol.fallback_until and now < memory.hunt_patrol.fallback_until
    if memory.loot_abandoned_scope ~= scope then
        memory.loot_abandoned, memory.loot_abandoned_scope = {}, scope
    end
    -- 经过掉落物时优先顺手捡；已经起跳的战斗先结束本次跳镖。
    local priority_drop
    if not star_jump and character.on_ground == true and type(world.drops) == "table" and #world.drops > 0 then
        priority_drop = loot.select(world, {local_only = true, radius = 60,
            abandoned = memory.loot_abandoned, context = context})
    end
    local mob, perch
    if star_jump then
        mob = star_jump.target
    elseif not priority_drop then
        mob, perch = combat.select(world, {hunt = true, effective_range = true, platform_only = local_only,
            config = bot.config or defaults, graph = memory.graph, context = context})
    end
    metric_call("target", mob)
    local drop
    if priority_drop then drop = priority_drop end
    if not mob and not drop then
        local route = {}
        if memory.hunt_action == "patrol" and memory.mover and memory.mover.edges then
            for _, edge in ipairs(memory.mover.edges) do route[edge.to] = true end
        end
        local options = {graph = memory.graph, route_platforms = route, abandoned = memory.loot_abandoned,
            local_only = local_only, context = context}
        if memory.hunt_drop then
            for _, observed in ipairs(world.drops or {}) do
                if observed.object_id == memory.hunt_drop.object_id then
                    local filtered = {character = world.character, owner = world.owner, mobs = world.mobs,
                        map_id = world.map_id, scene_generation = world.scene_generation,
                        inventory_info = world.inventory_info, nearby_drops = world.drops, drops = {observed}}
                    drop = loot.select(filtered, options)
                    break
                end
            end
            if not drop and not memory.loot_abandoned[memory.hunt_drop.object_id]
                and memory.mover and memory.mover.loot and memory.mover.loot.pickup_requested then
                drop = memory.hunt_drop
            end
        end
        drop = drop or loot.select(world, options)
    end
    if not mob and not drop and character.on_ground and character.platform
        and type(character.x) == "number" and type(character.y) == "number"
        and not (context.game.character or {}).attacking then
        local idle = memory.hunt_idle
        if not idle or idle.platform ~= character.platform
            or math.abs(character.x - idle.x) >= 5 or math.abs(character.y - idle.y) >= 5 then
            memory.hunt_idle = {x = character.x, y = character.y, platform = character.platform, since = now}
        elseif now - idle.since >= 10 then
            if memory.mover and memory.mover.status == "running" then move.stop(memory.mover) end
            io_module.event(context, "hunt/stalled", {platform = character.platform, seconds = now - idle.since})
            metric_call("event", "stuck", {map_id = world.map_id, platform = character.platform, unattributed = true})
            memory.hunt_patrol, memory.hunt_failures, memory.hunt_action = nil, 0, nil
            memory.hunt_idle = {x = character.x, y = character.y, platform = character.platform, since = now}
        end
    else
        memory.hunt_idle = nil
    end
    local action = mob and "combat" or drop and "loot" or "patrol"
    if memory.hunt_action and memory.hunt_action ~= action then
        if memory.mover then
            abort_sweep()
            move.stop(memory.mover)
            memory.mover.loot = nil
        end
        if memory.hunt_action == "loot" then
            context.game.player.pickup(false)
        elseif memory.hunt_action == "combat" then
            cancel_combat()
            context.game.player.skill(nil)
        end
        memory.hunt_action, memory.hunt_drop = action, nil
        if not perch then
            return nil
        end
    end
    memory.hunt_action = action
    local mover = ensure_mover()
    if mover then
        local status, reason
        if action == "combat" then
            status, reason = combat.step(context, world, mob, mover, {perch = perch, effective_range = true})
            if status ~= "failed" then heat_target_id = mob.object_id end
        elseif action == "loot" then
            memory.hunt_drop = drop
            status, reason = loot_step(drop, mover)
            if status ~= "running" then memory.hunt_drop = nil end
        else
            status, reason = hunt.step(context, world, memory.graph, mover)
        end
        if status == "failed" then
            if action == "combat" then metric_call("target", nil) end
            if reason == "no_progress" then
                metric_call("event", "stuck", {map_id = world.map_id, platform = character.platform, unattributed = true})
            end
            bot.last_error = reason
            if action == "combat" then
                local edge = mover.status == "failed" and mover.edges and mover.edges[mover.index or 1]
                if edge then
                    memory.hunt_failures = (memory.hunt_failures or 0) + 1
                    local portal_failure = edge.kind == "portal"
                    local structural = reason == "no_path" or reason == "unsupported_edge"
                        or reason == "invalid_edge" or reason == "character_unavailable" or portal_failure
                    if structural and edge.from and edge.to and edge.from ~= edge.to then
                        memory.blocked = memory.blocked or {}
                        local key = string.format("%d:%d", edge.from, edge.to)
                        if portal_failure then key = key .. ":portal" end
                        memory.blocked[key] = true
                    end
                end
                if reason == "retreat_blocked" or reason == "timeout" or reason == "no_progress"
                    or reason == "landing_mismatch" then
                    memory.hunt_action, memory.hunt_patrol, memory.hunt_idle = nil, nil, nil
                    memory.hunt_failures = 0
                end
                if not memory.hunt_error_at or now - memory.hunt_error_at >= 10 then
                    io_module.event(context, "error", {reason = reason, edge_kind = edge and edge.kind,
                        edge_from = edge and edge.from, edge_to = edge and edge.to, edge_x = edge and edge.x})
                    memory.hunt_error_at = now
                end
            end
        end
    end
    return heat_target_id
end
return M
