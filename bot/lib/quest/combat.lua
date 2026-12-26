-- 仅为当前任务所列的怪物决策；范围、障碍、命中重叠均按客户端现场核对。
local move = require("lib.move")
local terrain = require("lib.terrain")
local refuge = require("lib.refuge")
local io_module = require("lib.io")
local hunt_range = require("lib.hunt_range")
local M = {}
local low_events = {}
local function emit_low(ctx, name, detail)
    local now = (ctx.tick and ctx.tick.time) or 0
    if low_events[name] and now - low_events[name] < 5 then return end
    low_events[name] = now
    io_module.event(ctx, name, detail)
end

local function distance(left, right)
    local dx, dy = left.x - right.x, left.y - right.y
    return math.sqrt(dx * dx + dy * dy)
end

local function selectable(mob, skipped)
    return mob.active == true and mob.object_id and mob.platform and type(mob.x) == "number"
        and type(mob.y) == "number" and not skipped[mob.object_id] and (not mob.hp_percent or mob.hp_percent > 0)
end

local function select_perch(world, options, shot)
    local ctx, graph = options.context, options.graph
    local character = world.character
    if character.on_ground ~= true or world.monsters_complete ~= true or not graph.walls then return end
    local effect = shot.effects and shot.effects[1]
    if not effect or effect.obstruction ~= "ignore_terrain" or effect.origin ~= "caster" then return end
    local geometry = effect.geometry
    local maximum = geometry.far_x or geometry.kind == "rectangle" and math.max(-geometry.min_x, geometry.max_x)
    if not maximum then return end
    local scene = ctx.scene and ctx.scene.terrain
    local risk = refuge.ranged_risk(graph, scene and scene.monster_spawns, options.threats or world.mobs)
    if not risk then return end
    local function reaches(anchor, mob)
        local stance = {x = anchor.x, y = anchor.y, magic_origin_is_caster = character.magic_origin_is_caster}
        return hunt_range.aim(shot, stance, mob) == "inside"
    end
    -- A perch is a local tactical adjustment, not a chase across the map.
    local max_detour = math.max(160, 2 * maximum)
    local combat = ctx.state.combat
    local previous = combat and combat.perch
    local slots, targets, incumbent, locked = {}, {}
    for _, mob in ipairs(world.mobs or {}) do
        if selectable(mob, ctx.state.skipped_mobs) then
            targets[#targets + 1] = mob
            if previous and combat.target_key == mob.object_id then
                local index = previous.spot.platform
                local anchor = combat.moving == "perch" and previous.spot or character
                if risk[index] and index ~= mob.platform and anchor.platform == index
                    and reaches(anchor, mob) then
                    previous.risk = risk[index]
                    if previous.risk == 1 then return previous, mob end
                    incumbent, locked = previous, mob
                end
            end
        end
    end
    local function consider(mob, spot, rank, cost)
        if distance(character, spot) > max_detour then return end
        local earlier = slots[spot.platform]
        if not earlier or cost < earlier.cost
            or cost == earlier.cost and tostring(mob.object_id) < tostring(earlier.mob.object_id) then
            slots[spot.platform] = {mob = mob, spot = spot, risk = rank, cost = cost}
        end
    end
    for _, mob in ipairs(targets) do
        local rect = mob.attack_rect
        local left, right = mob.x, mob.x
        if rect then left, right = rect.left, rect.right end
        for index, rank in pairs(risk) do
            local source = graph.platforms[index]
            if (not incumbent or rank < incumbent.risk) and index ~= mob.platform
                and rect
                and source.left <= math.min(right + maximum, character.x + max_detour)
                and source.right >= math.max(left - maximum, character.x - max_detour) then
                if index == character.platform and reaches(character, mob) then
                    consider(mob, character, rank, 0)
                else
                    local point = hunt_range.approach(shot, character, mob, source)
                    if point then
                        point.platform, point.on_ground = index, true
                        consider(mob, point, rank, math.abs(point.x - character.x))
                    end
                end
            end
        end
    end
    local here = slots[character.platform]
    local destinations, better = {}, false
    for index, slot in pairs(slots) do
        destinations[index] = slot.risk
        if index ~= character.platform and (not here or slot.risk < here.risk) then better = true end
    end
    local last, now = ctx.state.perch_plan, ctx.tick.time
    if better and (not last or last.graph ~= graph or now - last.time >= 1) then
        ctx.state.perch_plan = {graph = graph, time = now}
        local observed = ctx.game.character or {}
        local movement = observed.movement or {}
        local path, _, index = terrain.plan(graph, character.platform, nil, {
            target_platforms = destinations, blocked = ctx.state.blocked, speed = movement.max_speed,
            max_jump_height = movement.max_jump_height, drop_policy = "conservative",
        })
        if path and index then
            local spot, x, length = slots[index].spot, character.x, 0
            for _, edge in ipairs(path) do
                local rise = edge.rise or (edge.target_y - edge.y) -- verified portals use explicit endpoint heights
                length = length + math.abs(edge.x - x) + math.abs(edge.destination - edge.x) + math.abs(rise)
                x = edge.destination
            end
            if length + math.abs(spot.x - x) <= max_detour then
                slots[index].path = path
                return slots[index], slots[index].mob
            end
        end
    end
    if here then return here, here.mob end
    return incumbent, locked
end

function M.stop(ctx, mover)
    if mover and mover.status == "running" then move.stop(mover) end
    ctx.game.player.move(nil)
    ctx.game.player.skill(nil)
    ctx.state.combat = nil
end

function M.select(world, options)
    local ctx, character = options.context, world.character
    local state, now = ctx.state, ctx.tick.time
    for id, deadline in pairs(state.skipped_mobs) do
        if now >= deadline then state.skipped_mobs[id] = nil end
    end
    local shot = hunt_range.resolve(options.config, character, ctx.game.inventory)
    local perch, target = select_perch(world, options, shot)
    if not target then
        local candidates = {}
        for _, mob in ipairs(world.mobs) do
            if selectable(mob, state.skipped_mobs) then
                if state.combat and not state.combat.perch and state.combat.target_key == mob.object_id then
                    return mob
                end
                candidates[#candidates + 1] = {mob = mob, distance = distance(character, mob)}
            end
        end
        table.sort(candidates, function(left, right)
            if left.distance ~= right.distance then return left.distance < right.distance end
            return left.mob.object_id < right.mob.object_id
        end)
        target = candidates[1] and candidates[1].mob
        if character.on_ground == true then
            local query = options.context.game.attack_terrain
            local remaining = 8 -- reserve query capacity for the actual dispatch check
            local function check(skill, object, direction, far)
                local cost = (skill == 3001004 or skill == 3001005 or skill == 3111006) and 2 or 1
                if not query or remaining < cost then return end
                remaining = remaining - cost
                if far then return query(skill, object, direction, far) end
                return query(skill, object, direction)
            end
            for _, row in ipairs(candidates) do
                if hunt_range.aim(shot, character, row.mob, nil, check, world, options.threats) == "inside" then
                    target = row.mob
                    break
                end
            end
        end
    end
    if state.combat and (not target or target.object_id ~= state.combat.target_key or state.combat.perch and not perch) then
        M.stop(ctx, state.mover)
    end
    return target, perch
end

function M.step(ctx, world, mob, mover, options)
    local player, character, state = ctx.game.player, world.character, ctx.state
    local now, key = ctx.tick.time, mob.object_id
    local combat = state.combat
    if not combat then
        combat = {target_key = key, started_at = now, progress_at = now, progress_hp = mob.hp_percent}
        state.combat = combat
    end
    local function finish(status, reason, remember_abandoned)
        M.stop(ctx, mover)
        if remember_abandoned then state.skipped_mobs[key] = now + 10 end
        return status, reason
    end
    if now - combat.started_at >= 15 then return finish("failed", "timeout", true) end
    local observed = ctx.game.character
    local shot = hunt_range.resolve(state.settings, character, ctx.game.inventory)
    local skill_id, can_skill = shot.skill_id, shot.action == "skill"
    local dx = mob.x - character.x
    local observed_facing = ctx.game.world and ctx.game.world.facing
    local facing = type(observed_facing) == "string" and observed_facing:lower() or nil
    local direction = dx >= 0 and "right" or "left"
    local function submit_attack()
        if can_skill then return player.skill(skill_id) end
        return player.attack()
    end
    if mob.hp_percent ~= nil and combat.progress_hp ~= nil and mob.hp_percent < combat.progress_hp then
        combat.progress_hp, combat.progress_at = mob.hp_percent, now
    end

    local function clear_attack()
        player.skill(nil)
        combat.action, combat.skill_id = nil, nil
    end
    local graph = state.graph
    local range_status, range_reason
    local requested_action = can_skill and "skill" or "attack"
    if character.on_ground == true and observed.on_rope ~= true then
        local aim
        range_status, range_reason, aim = hunt_range.aim(shot, character, mob, facing, ctx.game.attack_terrain,
            world, options.threats)
        direction = aim or direction
    else
        range_status, range_reason = "unknown", "attack_stance_unknown"
    end
    if combat.action and (range_status ~= "inside" or combat.action ~= requested_action
        or combat.skill_id ~= (can_skill and skill_id or nil) or facing ~= direction) then
        clear_attack()
    end
    if range_status == "settling" then
        player.move(nil)
        return "running", range_reason
    end
    -- Movement in an already-started transition may finish; the spacing check reruns on landing.
    if (range_status == "unknown" or range_status == "blocked") and character.on_ground == true then
        emit_low(ctx, "combat/attack_range_unverified", {reason = range_reason, object_id = mob.object_id,
            action = shot.action, skill_id = shot.skill_id})
        return finish("failed", "attack_range_unverified", true)
    end
    if range_status ~= "inside" then combat.progress_at = now end
    if character.platform == nil or mob.platform == nil then
        return finish("failed", "target_platform_unreachable", true)
    end
    local perch = options.perch
    local cross_shot = mob.platform ~= character.platform and (perch or range_status == "inside")
    if perch then
        local spot = perch.spot
        local changed = combat.perch ~= perch
        if changed then
            if mover and mover.status == "running" then move.stop(mover) end
            player.skill(nil)
            combat.moving, combat.action = "perch", nil
            combat.perch_path, combat.perch_walked = perch.path, nil
        end
        combat.perch = perch
        if mover and combat.moving == "perch" and mover.status == "running" then
            local status, reason = move.step(mover, ctx, world)
            if status == "failed" then return finish(status, reason or "move_failed", true) end
            return "running", "moving_to_perch"
        end
        local reason = range_status ~= "inside" and range_reason
        if character.platform ~= spot.platform or reason then
            if not mover then return finish("failed", "mover_unavailable", false) end
            if observed.attacking or not observed.action_idle then
                player.move(nil)
                return "running", "action_busy"
            end
            local path
            if character.platform ~= spot.platform then
                path, combat.perch_path = combat.perch_path, nil
            elseif not combat.perch_walked then
                path = {{kind = "walk", from = spot.platform, to = spot.platform,
                    x = character.x, destination = spot.x, rise = 0}}
                combat.perch_walked = true
            end
            if not path then
                emit_low(ctx, "combat/range_blocked", {reason = reason, object_id = mob.object_id})
                return finish("failed", "range_blocked", true)
            end
            local ok, err = move.set_path(mover, path)
            if not ok then return finish("failed", err or "no_path", true) end
            combat.moving = "perch"
            return "running", "moving_to_perch"
        end
        if changed or combat.moving == "perch" then
            combat.moving, combat.progress_at = nil, now
        end
    end
    local platform = graph.platforms[mob.platform]
    if observed.attacking or not observed.action_idle then
        player.move(nil)
        return "running", "action_busy"
    end
    if combat.moving == "cross_platform" and combat.goal_platform == mob.platform
        and mover and mover.status == "running" then
        local status, reason = move.step(mover, ctx, world)
        if status == "failed" then return finish("failed", reason or "move_failed", true) end
        if status == "running" then return "running", reason or "approaching" end
        combat.moving, combat.progress_at = nil, now
    end
    if mob.platform ~= character.platform and not cross_shot then
        if combat.moving ~= "cross_platform" or combat.goal_platform ~= mob.platform or mover.status ~= "running" then
            local movement = observed.movement or {}
            local model = type(movement.model) == "table" and movement.model or movement.defaults or movement.model_defaults or {}
            local edges, err = terrain.plan(state.graph, character.platform, mob.platform, {
                speed = movement.max_speed or model.max_speed,
                max_jump_height = movement.max_jump_height or model.max_jump_height,
                blocked = state.blocked or {},
            })
            if not edges or #edges == 0 then return finish("failed", err or "no_path", true) end
            local set, set_error = move.set_path(mover, edges)
            if not set then return finish("failed", set_error or "no_path", true) end
            combat.moving, combat.goal_platform = "cross_platform", mob.platform
        end
        local status, reason = move.step(mover, ctx, world)
        if status == "failed" then return finish("failed", reason or "move_failed", true) end
        return "running", reason or "approaching"
    end
    if combat.moving == "cross_platform" then
        if mover and mover.status == "running" then move.stop(mover) end
        combat.moving, combat.progress_at = nil, now
    end
    if now - combat.progress_at >= 3 then
        io_module.event(ctx, "combat_no_progress", {object_id = mob.object_id, template_id = mob.template_id})
        return finish("failed", "no_progress", true)
    end

    if range_status == "unknown" then
        player.move(nil)
        return "running", range_reason
    end
    if range_status ~= "inside" then
        local move_target = mob.object_id
        if combat.moving ~= "approach" or combat.move_target ~= move_target or mover.status ~= "running" then
            local point = hunt_range.approach(shot, character, mob, platform, world, options.threats)
            if not point then return finish("failed", "attack_stance_unavailable", true) end
            local destination = point.x
            local set, set_error = move.set_path(mover, {{
                kind = "walk", from = character.platform, to = character.platform,
                x = character.x, destination = destination, rise = 0,
            }})
            if not set then return finish("failed", set_error or "no_path", true) end
            combat.moving, combat.move_target = "approach", move_target
        end
        local status, reason = move.step(mover, ctx, world)
        if status == "failed" then return finish("failed", reason or "move_failed", true) end
        if status == "done" then combat.moving = nil end
        return "running", reason or "approaching"
    end

    if combat.moving == "approach" then
        if mover and mover.status == "running" then move.stop(mover) end
        combat.moving, combat.move_target = nil, nil
        player.skill(nil)
    end

    if shot.effects[1].facing ~= "independent" then
        if facing ~= "left" and facing ~= "right" then
            player.move(nil)
            return "running", "facing_unknown"
        end
        if facing ~= direction then
            player.move(direction)
            return "running", "facing"
        end
    end
    -- Until native ordering is exposed, only submit if every potentially
    -- selected monster in this direction is a task template.
    if world.monsters_complete ~= true then
        return finish("failed", "attack_range_unverified", true)
    end
    for _, other in ipairs(options.threats) do
        if other.active ~= false and not options.target_templates[other.template_id]
            and hunt_range.may_overlap(shot, character, other, direction) then
            emit_low(ctx, "combat/quest_target_overlap", {object_id = mob.object_id, conflicting_id = other.object_id})
            return finish("failed", "quest_target_overlap", true)
        end
    end
    player.move(nil)
    if shot.weapon_id and (observed.action_idle ~= true or shot.effects[1].evidence ~= "melee_skill_rectangle"
        and character.attack_profile.move_action ~= 4) then
        clear_attack()
        return "running", "attack_stance_settling"
    end
    local action = can_skill and "skill" or "attack"
    if combat.action ~= action or combat.skill_id ~= (can_skill and skill_id or nil) then
        local accepted, reason = submit_attack()
        if accepted == false then
            return finish("failed", "combat_action_" .. tostring(reason or "rejected"), false)
        end
        combat.action, combat.skill_id = action, action == "skill" and skill_id or nil
    end
    return "running", "attacking"
end

return M
