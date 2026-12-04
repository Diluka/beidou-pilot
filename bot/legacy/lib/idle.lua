local combat = require("legacy.lib.combat")
local move = require("lib.move")
local refuge = require("legacy.lib.refuge")
local io_module = require("lib.io")
local M = {}

local function target_key(mob) return mob.object_id ~= nil and mob.object_id or mob end

local function refuge_key(target) return target and target.kind .. ":" .. tostring(target.platform or target.rope) end

local function active_monsters(world)
    local result = {}
    for _, mob in ipairs(world.mobs or {}) do
        if mob.active ~= false and type(mob.x) == "number" and type(mob.y) == "number" then
            result[#result + 1] = mob
        end
    end
    return result
end

local function threat(character, monsters, radius, ignored, now)
    local selected, selected_distance
    for _, mob in ipairs(monsters) do
        local key = target_key(mob)
        local until_time = ignored[key]
        if until_time and now >= until_time then
            ignored[key] = nil
            until_time = nil
        end
        if not until_time and mob.platform == character.platform then
            local dx, dy = mob.x - character.x, mob.y - character.y
            local distance = math.sqrt(dx * dx + dy * dy)
            if
                distance <= radius
                and (
                    not selected
                    or distance < selected_distance
                    or distance == selected_distance and tostring(key) < tostring(target_key(selected))
                )
            then
                selected, selected_distance = mob, distance
            end
        end
    end
    return selected, selected_distance
end

function M.step(ctx, world, graph, ensure_mover, options)
    options = options or {}
    local refuge_only = options.refuge_only == true
    local state, character, player = ctx.state, world.character, ctx.game.player
    local observed, now = ctx.game.character or {}, world.now or ctx.tick.time
    local config = state.bot and state.bot.config or {}
    local monsters_known = type(world.mobs) == "table"
    local monsters_complete = not refuge_only
        or world.monsters_known == true and world.monsters_complete == true
    local monsters_located = true
    if monsters_known and refuge_only then
        for _, mob in ipairs(world.mobs) do
            if mob.active ~= false and (type(mob.x) ~= "number" or type(mob.y) ~= "number") then
                monsters_located = false
                break
            end
        end
    end
    local monsters_available = monsters_known and monsters_complete and monsters_located
    local monsters = monsters_known and active_monsters(world) or {}
    local guard = state.idle_guard
    local scope = tostring(world.map_id) .. ":" .. tostring(world.scene_generation)

    local function withdraw_combat()
        if guard and guard.action == "combat" then
            combat.step(ctx, world, nil, state.mover)
            guard.action, guard.target, guard.combat_platform = nil, nil, nil
        end
    end
    local function stop_refuge()
        if guard and guard.action == "refuge" and state.mover and state.mover.status == "running" then
            move.stop(state.mover)
        else
            player.move(nil)
            player.skill(nil)
        end
        if guard then
            guard.action, guard.target = nil, nil
        end
    end
    local function reset(reason)
        if guard then
            withdraw_combat()
            stop_refuge()
            if reason then
                io_module.event(ctx, "idle/recover", { reason = reason, platform = character and character.platform })
            end
        end
        guard = { scope = scope, ignored = {}, failed = {}, next_scan = now }
        state.idle_guard = guard
    end

    if not guard or guard.scope ~= scope then reset(guard and "scene_changed" or nil) end
    if not character or type(character.x) ~= "number" or type(character.y) ~= "number" then
        withdraw_combat()
        stop_refuge()
        return "waiting", "character_unavailable"
    end
    if refuge_only and guard.action == "combat" then
        withdraw_combat()
        guard.refuge, guard.next_scan = nil, now
    end
    local holding_rope = guard.refuge
        and guard.refuge.kind == "rope"
        and state.mover
        and state.mover.on_rope == true
        and state.mover.rope_index == guard.refuge.rope
        and character.on_ground == false
        and math.abs(character.x - guard.refuge.x) <= 10
        and math.abs(character.y - guard.refuge.y) <= 12
    if not monsters_available then
        withdraw_combat()
        if holding_rope then
            player.move(nil)
            player.skill(nil)
            return "waiting", "safe_rope"
        end
        stop_refuge()
        state.idle_guard = nil
        return "waiting", "monster_observation_unavailable"
    end
    if #monsters == 0 then
        withdraw_combat()
        if holding_rope then
            player.move(nil)
            player.skill(nil)
            return "waiting", "safe_rope"
        end
        stop_refuge()
        state.idle_guard = nil
        return "waiting", "clear"
    end

    for key, until_time in pairs(guard.failed) do
        if now >= until_time then guard.failed[key] = nil end
    end

    local radius = tonumber(config.idle_threat_radius) or 180
    local selected, selected_distance = threat(character, monsters, radius, guard.ignored, now)
    local attackable = observed.action_idle == true
        and not observed.attacking
        and character.on_ground == true
        and character.platform ~= nil

    if guard.action == "combat" then
        local current
        for _, mob in ipairs(monsters) do
            if target_key(mob) == guard.target then
                current = mob
                break
            end
        end
        local displaced = character.on_ground ~= true or character.platform ~= guard.combat_platform
        local dx, dy =
            current and current.x - character.x or math.huge, current and current.y - character.y or math.huge
        if
            displaced
            or not current
            or current.platform ~= character.platform
            or dx * dx + dy * dy > (radius + 60) * (radius + 60)
        then
            withdraw_combat()
            guard.refuge, guard.next_scan = nil, now
            io_module.event(
                ctx,
                "idle/recover",
                { reason = displaced and "combat_displaced" or "threat_left", platform = character.platform }
            )
        else
            local mover = ensure_mover()
            if not mover then return "waiting", "mover_unavailable" end
            local status, reason = combat.step(ctx, world, current, mover, { defensive = true })
            if status == "running" then return status, reason end
            guard.action, guard.target, guard.combat_platform = nil, nil, nil
            guard.next_scan = now
            if status == "failed" then
                guard.ignored[target_key(current)] = now + 5
                io_module.event(
                    ctx,
                    "idle/threat",
                    { result = "failed", reason = reason, object_id = current.object_id, platform = current.platform }
                )
            else
                io_module.event(
                    ctx,
                    "idle/threat",
                    { result = "cleared", object_id = current.object_id, platform = current.platform }
                )
            end
            return status, reason
        end
    end

    local refreshed, refreshed_target, refreshed_reason
    if guard.action == "refuge" then
        local mover = state.mover
        if not mover then
            guard.action, guard.target, guard.refuge, guard.next_scan = nil, nil, nil, now
        else
            if character.on_ground == true and character.platform ~= nil and now >= guard.next_scan then
                refreshed = true
                local displaced = guard.target.from_platform ~= nil
                    and character.platform ~= guard.target.from_platform
                    and character.platform ~= guard.target.platform
                refreshed_target, refreshed_reason = refuge.find(ctx, world, graph, {
                    allow_rope = true,
                    blocked = state.blocked or {},
                    failed = guard.failed,
                    rope_clearance = tonumber(config.idle_rope_clearance),
                    preferred = not displaced and guard.target or nil,
                })
                guard.next_scan = now + 1
                if displaced or refuge_key(refreshed_target) ~= refuge_key(guard.target) then
                    move.stop(mover)
                    io_module.event(ctx, "idle/recover", {
                        reason = displaced and "refuge_displaced" or "refuge_changed",
                        previous = refuge_key(guard.target),
                        next = refuge_key(refreshed_target),
                        detail = refreshed_reason,
                        platform = character.platform,
                    })
                    guard.action, guard.target, guard.refuge, guard.next_scan = nil, nil, nil, now
                end
            end
            if guard.action == "refuge" then
                local status, reason = move.step(mover, ctx, world)
                if status == "running" then
                    return status, refuge_only and "seeking_refuge" or reason or "seeking_refuge"
                end
                local target = guard.target
                guard.action, guard.target = nil, nil
                if
                    status == "done"
                    and target
                    and target.kind == "platform"
                    and character.on_ground == true
                    and character.platform == target.platform
                then
                    guard.refuge, guard.next_scan = target, now + 1
                    io_module.event(ctx, "idle/refuge", {
                        result = "arrived",
                        kind = target.kind,
                        platform = target.platform,
                        x = character.x,
                        y = character.y,
                    })
                    return "waiting", "safe_platform"
                elseif
                    status == "done"
                    and target
                    and target.kind == "rope"
                    and mover.on_rope == true
                    and mover.rope_index == target.rope
                    and character.on_ground == false
                    and math.abs(character.x - target.x) <= 10
                    and math.abs(character.y - target.y) <= 8
                then
                    guard.refuge, guard.next_scan = target, now + 1
                    io_module.event(
                        ctx,
                        "idle/refuge",
                        { result = "arrived", kind = target.kind, rope = target.rope, x = character.x, y = character.y }
                    )
                    return "waiting", "safe_rope"
                end
                local displaced = character.on_ground == false
                    or target and target.from_platform ~= nil and character.platform ~= target.from_platform and character.platform ~= target.platform
                    or target and target.kind == "rope" and status == "done" and not mover.on_rope
                if target and not displaced then guard.failed[refuge_key(target)] = now + 10 end
                guard.refuge, guard.next_scan = nil, now
                state.mover, state.mover_attempt_generation = nil, nil
                io_module.event(ctx, "idle/recover", {
                    reason = displaced and "refuge_displaced" or reason or "refuge_failed",
                    platform = character.platform,
                    kind = target and target.kind,
                })
            end
        end
    end

    if guard.refuge then
        local safe = guard.refuge.kind == "platform"
                and character.on_ground == true
                and character.platform == guard.refuge.platform
            or guard.refuge.kind == "rope"
                and state.mover
                and state.mover.on_rope == true
                and state.mover.rope_index == guard.refuge.rope
                and character.on_ground == false
                and math.abs(character.x - guard.refuge.x) <= 10
                and math.abs(character.y - guard.refuge.y) <= 12
        if not safe then
            guard.refuge, guard.next_scan = nil, now
            io_module.event(ctx, "idle/recover", { reason = "shelter_displaced", platform = character.platform })
        elseif guard.refuge.kind == "rope" then
            if now >= guard.next_scan then
                local clearance = tonumber(config.idle_rope_clearance) or 50
                for _, mob in ipairs(monsters) do
                    local dx, dy = mob.x - guard.refuge.x, mob.y - guard.refuge.y
                    if dx * dx + dy * dy < clearance * clearance then
                        guard.next_scan = now + 1
                        state.idle_rope_exit = {
                            started = now,
                            map_id = world.map_id,
                            scene_generation = world.scene_generation,
                            rope = guard.refuge.rope,
                            exit_platform = guard.refuge.exit_platform,
                            exit_y = guard.refuge.exit_y,
                            reason = "rope_threatened",
                        }
                        io_module.event(
                            ctx,
                            "idle/recover",
                            { reason = "rope_threatened", rope = guard.refuge.rope, object_id = mob.object_id }
                        )
                        player.skill(nil)
                        player.move("up")
                        return "running", "leaving_rope"
                    end
                end
                guard.next_scan = now + 1
            end
            player.move(nil)
            player.skill(nil)
            return "waiting", "safe_rope"
        elseif not selected and now < guard.next_scan then
            player.move(nil)
            player.skill(nil)
            return "waiting", "safe_platform"
        end
    end

    local function begin_combat(mob, distance)
        local mover = ensure_mover()
        if not mover then return "waiting", "mover_unavailable" end
        guard.action, guard.target, guard.combat_platform, guard.refuge =
            "combat", target_key(mob), character.platform, nil
        io_module.event(
            ctx,
            "idle/threat",
            { result = "engaged", object_id = mob.object_id, platform = mob.platform, distance = distance }
        )
        return combat.step(ctx, world, mob, mover, { defensive = true })
    end

    local refuge_wait_reason
    if character.on_ground == true and character.platform ~= nil and now >= guard.next_scan then
        local target, reason = refreshed_target, refreshed_reason
        if not refreshed then
            target, reason = refuge.find(ctx, world, graph, {
                allow_rope = true,
                blocked = state.blocked or {},
                failed = guard.failed,
                rope_clearance = tonumber(config.idle_rope_clearance),
            })
        end
        guard.next_scan = now + 1
        if target then
            if #target.path == 0 then
                guard.refuge = target
                player.move(nil)
                player.skill(nil)
                io_module.event(ctx, "idle/refuge", {
                    result = "holding",
                    kind = target.kind,
                    platform = target.platform,
                    x = character.x,
                    y = character.y,
                })
                return "waiting", "safe_platform"
            end
            local mover = ensure_mover()
            if not mover then return "waiting", "mover_unavailable" end
            target.from_platform = character.platform
            local ok, set_error = move.set_path(mover, target.path)
            if ok then
                guard.action, guard.target, guard.refuge = "refuge", target, nil
                io_module.event(ctx, "idle/refuge", {
                    result = "moving",
                    kind = target.kind,
                    platform = target.platform,
                    rope = target.rope,
                    x = target.x,
                    y = target.y,
                    edges = #target.path,
                })
                return "running", "seeking_refuge"
            end
            guard.failed[refuge_key(target)] = now + 10
            reason = set_error or "set_path_failed"
        end
        refuge_wait_reason = reason or "no_refuge"
        if not guard.wait_at or now - guard.wait_at >= 10 then
            guard.wait_at = now
            io_module.event(ctx, "idle/wait", { reason = refuge_wait_reason, platform = character.platform })
        end
    end

    if not refuge_only and selected and attackable then return begin_combat(selected, selected_distance) end
    player.move(nil)
    player.skill(nil)
    if refuge_only and character.on_ground == true then return "waiting", refuge_wait_reason or "no_refuge" end
    return "waiting", character.on_ground == true and "no_refuge" or "airborne"
end

return M
