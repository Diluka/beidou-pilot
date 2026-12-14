-- 只追逐任务缺口对应的单件掉落。原版拾取没有对象参数，附近物品均需校验背包容量。
local move = require("lib.move")
local terrain = require("lib.terrain")
local M = {}

local function distance(left, right)
    if not left or type(left.x) ~= "number" or type(left.y) ~= "number"
        or type(right.x) ~= "number" or type(right.y) ~= "number" then
        return nil
    end
    local dx, dy = left.x - right.x, left.y - right.y
    return math.sqrt(dx * dx + dy * dy)
end

-- 贴身掉落允许在附近有怪时顺手捡；更远的掉落仍需周围安全。
local CLOSE_PICKUP_RADIUS = 60
local function low_hp(world)
    local character = world and world.character
    return not character or type(character.hp) ~= "number" or type(character.max_hp) ~= "number"
        or character.max_hp <= 0 or character.hp / character.max_hp < 0.4
end

local function mob_near(world)
    local character = world and world.character
    if not character or type(world.mobs) ~= "table" then return true end
    for _, mob in ipairs(world.mobs) do
        local alive = mob.active == true or (mob.active == nil
            and type(mob.hp_percent) == "number" and mob.hp_percent > 0)
        if alive then
            local mob_distance = distance(character, mob)
            if mob_distance == nil or mob_distance <= 80 then return true end
        end
    end
    return false
end

-- Only allow stacking if the observer actually supplies a per-item stack limit.
local function capacity_check(world, drop)
    local inventory = world.inventory_info
    if type(inventory.items) ~= "table" or type(inventory.capacities) ~= "table" then
        return false, {reason = "inventory_unavailable", item_id = drop.item_id}
    end
    if type(drop.money) == "number" and drop.money > 0 then return true end
    local id = tonumber(drop.item_id)
    local kind = id and math.floor(id / 1000000)
    if not id or id % 1 ~= 0 or not kind or kind < 1 or kind > 5 then
        return false, {reason = "item_type_unknown", item_id = drop.item_id}
    end
    local capacity = tonumber(inventory.capacities[tostring(kind)] or inventory.capacities[kind])
    local info = {inventory_type = kind, capacity = capacity, item_id = id}
    if not capacity or capacity < 1 or capacity % 1 ~= 0 then info.reason = "capacity_unknown"; return false, info end
    local used, slots, can_stack, stack_unknown, stack_supported = 0, {}, false, false, false
    for _, item in ipairs(inventory.items) do
        local item_kind = tonumber(item.inventory_type)
        if not item_kind or item_kind % 1 ~= 0 or item_kind < 1 or item_kind > 5 then
            info.reason = "slots_unknown"; return false, info
        end
        if item_kind == kind then
            local slot = tonumber(item.slot)
            if not slot or slot < 1 or slot > capacity or slot % 1 ~= 0 or slots[slot] then
                info.reason = "slots_unknown"; return false, info
            end
            slots[slot], used = true, used + 1
            if kind ~= 1 and tonumber(item.item_id) == id then
                local quantity, maximum = tonumber(item.quantity), tonumber(item.stack_max)
                if quantity and maximum and maximum > 0 then
                    stack_supported = true
                    if quantity < maximum then can_stack = true end
                else
                    stack_unknown = true
                end
            end
        end
    end
    info.used = used
    if used < capacity or can_stack then return true end
    info.stack_max_supported = stack_supported
    info.reason = stack_unknown and "stack_capacity_unknown" or "full"
    return false, info
end

local function capacity_event(context, world, info)
    local state = context.state
    local scope = tostring(world.map_id) .. ":" .. tostring(world.scene_generation)
    if state.loot_capacity_scope ~= scope then state.loot_capacity_scope, state.loot_capacity_events = scope, {} end
    local key = tostring(info.inventory_type) .. ":" .. info.reason
    local now = context.tick.time
    local previous = state.loot_capacity_events[key]
    if previous and now - previous < 10 then return end
    state.loot_capacity_events[key] = now
    local full = info.reason == "full" or info.reason == "stack_capacity_unknown"
    require("lib.io").event(context, full and "loot/inventory_full" or "loot/inventory_unknown", info)
end

function M.stop(ctx)
    local mover = ctx.state.loot_mover
    if not mover then return end
    if mover.status == "running" then move.stop(mover) end
    ctx.game.player.pickup(false)
    ctx.state.loot_mover = nil
end

function M.select(ctx, world, missing)
    if not next(missing) or world.drops_complete ~= true or type(world.drops) ~= "table" then return end
    if low_hp(world) or world.monsters_complete ~= true then return end
    local actor, state = world.character, ctx.state
    local threatened = mob_near(world)
    local best, best_distance
    for _, drop in ipairs(world.drops) do
        if drop.landed == true then
            local d = distance(actor, drop)
            if not d then return end
            local wanted = missing[drop.item_id] and drop.object_id and drop.platform
                and not state.loot_abandoned[drop.object_id] and (not threatened or d <= CLOSE_PICKUP_RADIUS)
            if wanted or d <= 100 then
                local allowed, info = capacity_check(world, drop)
                if not allowed then
                    capacity_event(ctx, world, info)
                    if d <= 100 then return end
                elseif wanted then
                    local local_drop = drop.platform == actor.platform
                    if not best or local_drop and best.platform ~= actor.platform
                        or local_drop == (best.platform == actor.platform) and (d < best_distance
                            or d == best_distance and drop.object_id < best.object_id) then
                        best, best_distance = drop, d
                    end
                end
            end
        end
    end
    return best
end

local function fail(ctx, world, drop, mover, state, reason)
    local edge = mover.status == "failed" and mover.edges and mover.edges[mover.index or 1]
    if edge or reason == "no_path" and world.character.platform ~= drop.platform then
        ctx.state.hunt_failures = (ctx.state.hunt_failures or 0) + 1
        if edge and edge.from and edge.to and edge.from ~= edge.to then
            local key = string.format("%d:%d", edge.from, edge.to)
            if edge.kind == "portal" then key = key .. ":portal" end
            ctx.state.blocked[key] = true
        end
    end
    M.stop(ctx)
    ctx.state.loot_abandoned[drop.object_id] = true
    require("lib.io").event(ctx, "loot", {
        object_id = drop.object_id, item_id = drop.item_id, reason = reason,
        attempts = state.attempt + 1, edge_kind = edge and edge.kind,
        edge_from = edge and edge.from, edge_to = edge and edge.to, edge_x = edge and edge.x,
    })
    return "failed", reason
end

function M.step(ctx, world, drop, mover)
    local player, character, now = ctx.game.player, world.character, ctx.tick.time
    local state = mover.loot
    if not state then
        state = {object_id = drop.object_id, attempt = 0, started_at = now}
        mover.loot = state
    end
    if state.pulse then
        player.pickup(false)
        state.pulse = false
        return "running", "waiting"
    end
    if state.cross_platform and mover.status == "failed" then
        return fail(ctx, world, drop, mover, state, mover.reason or "move_failed")
    end

    if character.platform ~= drop.platform then
        if state.cross_platform and mover.status == "done" then
            return fail(ctx, world, drop, mover, state, "landing_mismatch")
        end
        if not state.cross_platform then
            local path, reason = terrain.plan(ctx.state.graph, character.platform, drop.platform,
                {blocked = ctx.state.blocked})
            if not path or #path == 0 then
                return fail(ctx, world, drop, mover, state, reason or "no_path")
            end
            local ok, set_reason = move.set_path(mover, path)
            if not ok then return fail(ctx, world, drop, mover, state, set_reason or "move_failed") end
            state.cross_platform = true
            require("lib.io").event(ctx, "loot/navigate", {object_id = drop.object_id,
                from = character.platform, to = drop.platform})
        end
        local status, reason = move.step(mover, ctx, world)
        if status == "failed" then return fail(ctx, world, drop, mover, state, reason or "move_failed") end
        return "running", "cross_platform"
    end
    if state.cross_platform then
        if mover.status == "running" then move.stop(mover) end
        state.cross_platform, state.started_at = nil, now
    end
    local drop_distance = distance(character, drop)

    local function retry(reason)
        if mover.status == "running" then move.stop(mover) end
        player.pickup(false)
        if state.attempt == 0 then
            state.attempt = 1
            state.started_at = now
            return "running", "retry"
        end
        return fail(ctx, world, drop, mover, state, reason)
    end

    if type(now) ~= "number" or type(state.started_at) ~= "number" or now - state.started_at >= 5 then
        return retry("timeout")
    end
    if drop_distance == nil then return retry("drop_position_unavailable") end

    if drop_distance > 25 then
        if state.moving_to ~= drop.x or state.moving_platform ~= character.platform or mover.status ~= "running" then
            local ok, reason = move.set_path(mover, {{
                kind = "walk", from = character.platform, to = character.platform,
                x = character.x, destination = drop.x, rise = 0,
            }})
            if not ok then return retry(reason or "move_failed") end
            state.moving_to, state.moving_platform = drop.x, character.platform
        end
        local status, reason = move.step(mover, ctx, world)
        if status == "failed" then return retry(reason or "move_failed") end
        if status == "running" then return "running", "moving" end
        if distance(character, drop) > 25 then
            state.moving_to = nil
            return "running", "moving"
        end
    elseif mover.status == "running" then
        move.stop(mover)
    end

    -- 只在贴近任务物品时提交一拍；下一拍必撤，库存变化才算进度。
    local ok, reason = player.pickup()
    if not ok then return retry(reason or "pickup_rejected") end
    state.pulse = true
    return "running", "picking"
end

return M
