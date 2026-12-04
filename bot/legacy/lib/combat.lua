local move = require("lib.move")
local terrain = require("lib.terrain")
local refuge = require("legacy.lib.refuge")
local io_module = require("lib.io")
local hunt_range = require("lib.hunt_range")
local M = {}
local abandoned, selection_scope = {}, nil
local low_events = {}
local CLAW_JUMP_MIN_RANGE = 20 -- 重叠时先拉距。
local CLAW_GROUND_MIN_RANGE = 80 -- 近身跳镖区间的保守上限，不是原版命中公式。
local CLAW_JUMP_MIN_HEIGHT = 20 -- V17 同层样本：13px 时拒绝，20px 时可派发。

local function emit_low(ctx, name, detail)
    local now = (ctx.tick and ctx.tick.time) or 0
    if low_events[name] and now - low_events[name] < 5 then return end
    low_events[name] = now
    io_module.event(ctx, name, detail)
end

local function count_item(ctx, item_id)
    local inventory = ctx.game and ctx.game.inventory
    if type(inventory) ~= "table" then return nil end
    local items = inventory.items
    if type(items) ~= "table" then
        if type(inventory[1]) == "table" or #inventory > 0 then items = inventory else return nil end
    end
    local total = 0
    for _, item in ipairs(items) do
        if type(item) == "table" and tonumber(item.item_id) == item_id then
            total = total + (tonumber(item.quantity) or 0)
        end
    end
    return total
end
local active_target, active_player, active_mover, active_state

local function release_active(preserve_action)
    local combat = active_state and active_state.combat
    if active_mover and active_mover.status == "running" then
        if preserve_action == true then
            move.stop_preserving_action(active_mover)
        else
            move.stop(active_mover)
        end
    elseif active_player then
        active_player.move(nil)
    end
    if active_player then
        if preserve_action ~= true then active_player.skill(nil) end
        if combat and combat.star_jump then active_player.jump(false) end
    end
    if active_state then active_state.combat = nil end
    active_target, active_player, active_mover, active_state = nil, nil, nil, nil
end

local function distance(left, right)
    local dx, dy = left.x - right.x, left.y - right.y
    return math.sqrt(dx * dx + dy * dy)
end

local function target_key(mob)
    return mob.object_id ~= nil and mob.object_id or mob
end

local function is_excluded(exclude, object_id)
    if type(exclude) ~= "table" then return false end
    if exclude[object_id] == true then return true end
    for _, excluded_id in ipairs(exclude) do
        if excluded_id == object_id then return true end
    end
    return false
end

local function ranged_range(config, observed)
    local skills = observed and observed.skills
    local level
    if type(skills) == "table" and observed.skills_complete ~= false then
        local record = skills[tostring(tonumber(config.ranged_skill_id) or 3000002)]
        level = type(record) == "table" and tonumber(record.level) or 0
    else
        level = tonumber(config.ranged_skill_level) or 0
    end
    return (tonumber(config.attack_range) or 110) + level * (tonumber(config.ranged_skill_bonus_per_level) or 15)
end

local function claw_equipped(inventory)
    if inventory and inventory.status == "ok" then
        for _, item in ipairs(inventory.equipped or {}) do
            if item.slot == -11 then return item.item_id // 10000 == 147 end
        end
    end
    return false
end

local function attack_limits(config, observed, claw)
    if claw then
        return math.max(tonumber(config.min_range) or 60, CLAW_GROUND_MIN_RANGE), ranged_range(config, observed)
    end
    if (config.attack_mode or "melee") == "melee" then return 0, 60 end
    return tonumber(config.min_range) or 60, ranged_range(config, observed)
end

local function clear_landing_strip(graph, platform_id, foot, height, floor_y, sign, clearance, threats)
    local platform = graph and graph.platforms[platform_id]
    if not platform or not threats or foot - clearance < platform.left or foot + clearance > platform.right
        or terrain.platform_at(graph, foot + sign * clearance, floor_y, 12) ~= platform_id then return false end
    for i = 1, #(graph.walls or {}), 3 do
        local x, top, bottom = graph.walls[i], graph.walls[i + 1], graph.walls[i + 2]
        if math.abs(x - foot) <= clearance and top < floor_y and bottom >= height then return false end
    end
    for _, threat in ipairs(threats) do
        if threat.active ~= false and threat.platform == platform_id then
            local ahead = (threat.x - foot) * sign
            if ahead >= 0 and ahead <= clearance + 36 then return false end
        end
    end
    return true
end

local function cross_range(character, mob, graph, minimum, maximum)
    local source, target = graph.platforms[character.platform], graph.platforms[mob.platform]
    if not source or not target or not character.on_ground then return "geometry_unavailable" end
    local margin = math.max(16, math.min(40, minimum / 2))
    if character.x - source.left < margin or source.right - character.x < margin
        or mob.x < target.left or mob.x > target.right then return "platform_boundary" end
    local dx = math.abs(mob.x - character.x)
    if dx < minimum then return "too_close" end
    if distance(character, mob) > maximum then return "out_of_range" end
    if math.abs(mob.y - character.y) > 40 then return "height_difference" end
    local left, right = math.min(character.x, mob.x), math.max(character.x, mob.x)
    for i = 1, #graph.walls, 3 do
        local x, top, bottom = graph.walls[i], graph.walls[i + 1], graph.walls[i + 2]
        if math.abs(x - character.x) < margin and top < character.y and bottom >= character.y - 40 then
            return "wall"
        end
        if x >= left and x <= right then
            -- Foothold walls often start at floor height and extend downward.
            -- Only a wall entering the above-ground attack band blocks the shot.
            local y = dx > 0 and character.y + (mob.y - character.y) * ((x - character.x) / (mob.x - character.x))
                or math.max(character.y, mob.y)
            if top < y and bottom >= (dx > 0 and y or math.min(character.y, mob.y)) - 40 then return "wall" end
        end
    end
    return nil
end

local function selectable(mob, exclude)
    return mob.active == true and mob.template_id ~= nil and mob.template_id ~= ""
        and mob.platform ~= nil and type(mob.x) == "number" and type(mob.y) == "number"
        and not is_excluded(exclude, mob.object_id) and not abandoned[target_key(mob)]
        and not (mob.hp_percent ~= nil and mob.hp_percent <= 0) and not (mob.hp ~= nil and mob.hp <= 0)
end

local function select_perch(world, options, shot)
    local ctx, graph, config = options.context, options.graph, options.config
    local character = world.character
    if character.on_ground ~= true or world.monsters_complete ~= true or not graph.walls then return end
    local minimum, maximum
    if shot then
        local effect = shot.effects and shot.effects[1]
        if not effect or effect.obstruction ~= "ignore_terrain" or effect.origin ~= "caster" then return end
        local geometry = effect.geometry
        minimum = 0 -- only a tactical search envelope, never passed as a native near boundary
        maximum = geometry.far_x or geometry.kind == "rectangle" and math.max(-geometry.min_x, geometry.max_x)
        if not maximum then return end
    else
        minimum, maximum = attack_limits(config, ctx.game.character, claw_equipped(ctx.game.inventory))
    end
    local scene = ctx.scene and ctx.scene.terrain
    local risk = refuge.ranged_risk(graph, scene and scene.monster_spawns, options.threats or world.mobs)
    if not risk then return end
    local function reaches(anchor, mob)
        if not shot then return not cross_range(anchor, mob, graph, minimum, maximum) end
        local stance = {x = anchor.x, y = anchor.y, magic_origin_is_caster = character.magic_origin_is_caster}
        return hunt_range.aim(shot, stance, mob) == "inside"
    end
    -- A perch is a local tactical adjustment, not a chase across the map.
    local max_detour = math.max(160, 2 * maximum)
    local combat = ctx.state.combat
    local previous = combat and combat.perch
    local slots, targets, incumbent, locked = {}, {}
    for _, mob in ipairs(world.mobs or {}) do
        if selectable(mob, options.exclude) then
            targets[#targets + 1] = mob
            if previous and combat.target_key == target_key(mob) then
                local index = previous.spot.platform
                local anchor = combat.moving == "perch" and previous.spot or character
                if risk[index] and index ~= mob.platform and anchor.platform == index
                    and (not options.platform_only or index == character.platform)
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
    local margin = math.max(16, math.min(40, minimum / 2)) + 12
    for _, mob in ipairs(targets) do
        local rect = shot and mob.attack_rect
        local left, right = mob.x, mob.x
        if rect then left, right = rect.left, rect.right end
        for index, rank in pairs(risk) do
            local source = graph.platforms[index]
            if (not incumbent or rank < incumbent.risk) and index ~= mob.platform
                and (not options.platform_only or index == character.platform)
                and (not shot or rect)
                and source.left <= math.min(right + maximum, character.x + max_detour)
                and source.right >= math.max(left - maximum, character.x - max_detour) then
                if index == character.platform and reaches(character, mob) then
                    consider(mob, character, rank, 0)
                elseif shot then
                    local point = hunt_range.approach(shot, character, mob, source)
                    if point then
                        point.platform, point.on_ground = index, true
                        consider(mob, point, rank, math.abs(point.x - character.x))
                    end
                else
                    local segments = source.segments
                    for i = 1, #segments, 4 do
                        local x1, x2, y1, y2 = segments[i], segments[i + 1], segments[i + 2], segments[i + 3]
                        -- Leave room for the walk controller's 12px stopping tolerance.
                        for side = -1, 1, 2 do
                            local a, b = mob.x + side * minimum, mob.x + side * maximum
                            local left = math.max(x1 + 12, source.left + margin, math.min(a, b) + 12)
                            local right = math.min(x2 - 12, source.right - margin, math.max(a, b) - 12)
                            if left <= right then
                                local x = (left + right) / 2
                                local slope = (y2 - y1) / (x2 - x1)
                                local spot = {platform = index, x = x, y = y1 + (x - x1) * slope, on_ground = true}
                                local clear = true
                                for offset = -12, 12, 12 do
                                    if cross_range({platform = index, x = x + offset,
                                        y = spot.y + offset * slope, on_ground = true}, mob, graph, minimum, maximum) then
                                        clear = false
                                        break
                                    end
                                end
                                if clear then consider(mob, spot, rank, math.abs(x - character.x)) end
                            end
                        end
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

function M.select(world, options)
    options = options or {}
    local character = world and world.character
    if not character or type(character.x) ~= "number" or type(character.y) ~= "number"
        or character.platform == nil then
        release_active()
        return nil
    end

    local scope = tostring(world.map_id) .. ":" .. tostring(world.scene_generation)
    if selection_scope ~= scope then
        release_active()
        abandoned, selection_scope = {}, scope
    end
    local now = options.context and options.context.tick and options.context.tick.time or world.now
    if type(now) == "number" then
        for key, until_time in pairs(abandoned) do
            if type(until_time) == "number" and now >= until_time then abandoned[key] = nil end
        end
    end

    local shot = options.effective_range and options.context and options.context.game
        and hunt_range.resolve(options.config or {}, character, options.context.game.inventory)
    if options.hunt and options.config and options.graph and options.context and options.context.game then
        local perch, mob = select_perch(world, options, shot)
        if perch then
            if active_target ~= nil and active_target ~= target_key(mob) then release_active() end
            emit_low(options.context, "combat/perch", {object_id = mob.object_id,
                platform = perch.spot.platform, target_platform = mob.platform, risk = perch.risk})
            return mob, perch
        end
    end
    if not shot and options.hunt and options.config and ((options.config.attack_mode or "melee") ~= "melee"
        or options.context and claw_equipped(options.context.game.inventory)) then
        -- Without a safe shot, retain the existing ranged same-platform fallback.
        options = {hunt = true, platform_only = true, exclude = options.exclude}
    end
    if active_state and active_state.combat and active_state.combat.perch then release_active() end

    local owner = world.owner
    local origin, limit
    if not options.hunt and owner and owner.present ~= false then
        if type(owner.x) ~= "number" or type(owner.y) ~= "number" then
            release_active()
            return nil
        end
        origin, limit = owner, 300
    else
        origin, limit = character, options.hunt and math.huge or 200
    end

    if active_target ~= nil then
        local locked
        for _, mob in ipairs(world.mobs or {}) do
            if target_key(mob) == active_target then locked = mob; break end
        end
        local leash_origin = owner and owner.present ~= false and owner or character
        if locked and selectable(locked, options.exclude)
            and (not options.platform_only or locked.platform == character.platform)
            and (options.hunt or distance(leash_origin, locked) <= 400) then
            return locked
        end
        release_active()
    end

    local candidates = {}
    for _, mob in ipairs(world.mobs or {}) do
        if selectable(mob, options.exclude) and (not options.platform_only or mob.platform == character.platform) then
            local range = distance(origin, mob)
            if range <= limit then candidates[#candidates + 1] = {mob = mob, distance = range} end
        end
    end
    table.sort(candidates, function(left, right)
        if left.distance ~= right.distance then return left.distance < right.distance end
        local left_id, right_id = left.mob.object_id, right.mob.object_id
        if type(left_id) == "number" and type(right_id) == "number" then return left_id < right_id end
        return tostring(left_id) < tostring(right_id)
    end)
    local selected = candidates[1] and candidates[1].mob or nil
    if shot and character.on_ground == true then
        local query = options.context.game.attack_terrain
        local remaining = 8 -- reserve query capacity for the actual dispatch check
        local function check(skill, object, direction, far)
            local cost = (skill == 3001004 or skill == 3001005) and 2 or 1
            if not query or remaining < cost then return end
            remaining = remaining - cost
            if far then return query(skill, object, direction, far) end
            return query(skill, object, direction)
        end
        for _, row in ipairs(candidates) do
            if hunt_range.aim(shot, character, row.mob, nil, check, world, options.threats) == "inside" then
                selected = row.mob
                break
            end
        end
    end
    if active_target ~= nil and (not selected or target_key(selected) ~= active_target) then release_active() end
    return selected
end

function M.step(ctx, world, mob, mover, options)
    local player = ctx and ctx.game and ctx.game.player
    local character = world and world.character
    local now = ctx and ctx.tick and ctx.tick.time or world and world.now
    options = options or {}
    local defensive = options.defensive == true
    if not player or type(now) ~= "number" or not character
        or type(character.x) ~= "number" or type(character.y) ~= "number" then
        if player then
            player.move(nil)
            if options.preserve_action ~= true then player.skill(nil) end
        end
        release_active(options.preserve_action)
        if ctx and ctx.state then ctx.state.combat = nil end
        return "failed", "character_unavailable"
    end
    if not mob then
        release_active(options.preserve_action)
        player.move(nil)
        if options.preserve_action ~= true then player.skill(nil) end
        if ctx.state then ctx.state.combat = nil end
        return "failed", "target_unavailable"
    end

    local key = target_key(mob)
    local current
    if type(world.mobs) == "table" then
        for _, observed in ipairs(world.mobs) do
            if target_key(observed) == key then current = observed; break end
        end
        if not current then
            if active_target == key then release_active() else player.move(nil); player.skill(nil) end
            if ctx.state then ctx.state.combat = nil end
            return "done", "killed"
        end
    else
        current = mob
    end
    if current.active == false or current.hp_percent ~= nil and current.hp_percent <= 0
        or current.hp ~= nil and current.hp <= 0 then
        if active_target == key then release_active() else player.move(nil); player.skill(nil) end
        if ctx.state then ctx.state.combat = nil end
        return "done", "killed"
    end
    mob = current
    local state = ctx.state or {}
    if not ctx.state then ctx.state = state end
    if active_target ~= nil and active_target ~= key then release_active() end
    local combat = state.combat
    if not combat or combat.target_key ~= key then
        if combat then player.move(nil); player.skill(nil) end
        combat = {
            target_key = key, started_at = now, progress_at = now,
            progress_hp = mob.hp_percent, repositioned = false,
        }
        state.combat = combat
    end
    active_target, active_player, active_mover, active_state = key, player, mover, state

    local function finish(status, reason, remember_abandoned)
        if active_target == key then release_active() else player.move(nil); player.skill(nil) end
        if remember_abandoned then
            local retryable = reason == "retreat_blocked" or reason == "timeout" or reason == "no_progress"
                or reason == "landing_mismatch" or reason == "target_platform_unreachable" or reason == "range_blocked"
                or reason == "attack_range_unverified" or reason == "attack_stance_unavailable"
                or reason == "quest_target_overlap"
            abandoned[key] = (options.effective_range or state.bot and state.bot.behavior_kind == "hunt")
                and retryable and now + 10 or true
        end
        state.combat = nil
        return status, reason
    end

    if not (state.bot and state.bot.behavior_kind == "hunt") and world.owner and world.owner.present ~= false
        and type(world.owner.x) == "number" and type(world.owner.y) == "number"
        and distance(world.owner, mob) > 400 then
        return finish("failed", "leash_exceeded", true)
    end
    if now - combat.started_at >= 15 then return finish("failed", "timeout", true) end
    local config = world.config or state.bot and state.bot.config or {}
    local attack_mode = config.attack_mode or "melee"
    local observed = ctx.game.character or {}
    local shot = options.effective_range and not defensive and hunt_range.resolve(config, character, ctx.game.inventory)
    local claw = not shot and not defensive and claw_equipped(ctx.game.inventory)
    local min_range, attack_range
    if not shot then min_range, attack_range = attack_limits(config, observed, claw) end
    local skill_id = shot and shot.skill_id or tonumber(config.attack_skill_id) or 0
    local mp_cost = tonumber(config.skill_mp_cost) or 10
    local can_skill
    if shot then
        can_skill = shot.action == "skill"
    else
        can_skill = attack_mode == "skill" and skill_id > 0 and character.mp ~= nil and character.mp >= mp_cost
    end
    local dx = mob.x - character.x
    local horizontal_distance = math.abs(dx)
    local observed_facing = ctx.game.world and ctx.game.world.facing
    local facing = type(observed_facing) == "string" and observed_facing:lower() or nil
    local direction = dx == 0 and claw and facing or (dx >= 0 and "right" or "left")
    local function submit_attack()
        if can_skill then return player.skill(skill_id) end
        return player.attack()
    end
    if mob.hp_percent ~= nil and combat.progress_hp ~= nil and mob.hp_percent < combat.progress_hp then
        combat.progress_hp, combat.progress_at, combat.repositioned = mob.hp_percent, now, false
    end

    local function clear_attack()
        player.skill(nil)
        combat.action, combat.skill_id, combat.pulse_at = nil, nil, nil
    end
    local function settle_pulse(still_safe, slot)
        if not combat.pulse_at then return end
        if still_safe and now - combat.pulse_at < 0.09 then
            slot = slot or player.status().slots.attack
            local session = ctx.tick.script_id
            if slot.session_id == session and not (slot.feedback_session_id == session and slot.dispatched) then return end
        end
        clear_attack()
    end
    local graph = state.graph or mover and mover.graph
    local range_status, range_reason
    if shot then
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
    end
    local jump = combat.star_jump
    if jump then
        if not claw or world.map_id ~= jump.map_id or world.scene_generation ~= jump.scene_generation
            or mob.platform ~= jump.platform or character.on_ground == nil or observed.on_rope == true then
            return finish("failed", "jump_shot_interrupted", false)
        end
        if character.on_ground == true then
            settle_pulse(false)
            if jump.airborne then
                if not jump.released then player.jump(false) end
                if jump.steering then player.move(nil) end
                combat.star_jump, combat.jump_setup = nil, nil
                return "running", "jump_landed"
            end
            if now - jump.started_at >= 0.35 then return finish("failed", "no_progress", true) end
            return "running", "jump_launching"
        end
        jump.airborne = true
        local velocity = observed.physics and observed.physics.velocity
        local vy = velocity and velocity.y
        local rising = vy and vy < 0 or not vy and character.y < jump.y
        local can_throw = rising and mob.y - character.y >= CLAW_JUMP_MIN_HEIGHT
            and horizontal_distance >= CLAW_JUMP_MIN_RANGE and horizontal_distance <= attack_range
            and direction == jump.direction and (not facing or facing == direction)
            and observed.action_idle == true and not observed.attacking
        if combat.pulse_at then
            local slot = player.status().slots.attack
            local session = ctx.tick.script_id
            jump.dispatched = slot.session_id == session and slot.feedback_session_id == session and slot.dispatched
                and (jump.skill_id and slot.input_skill_id == jump.skill_id and slot.reason == "native_skill_admitted"
                    or not jump.skill_id and slot.input_action == "attack")
            settle_pulse(can_throw, slot)
        end
        if jump.shot_attempted and not combat.pulse_at and not jump.released then
            player.jump(false)
            jump.released = true
        end
        -- Keep the jump key stable through dispatch; the skill waits for native keys to settle.
        if not jump.shot_attempted and can_throw then
            local accepted, reason = submit_attack()
            if accepted == false then
                return finish("failed", "combat_action_" .. tostring(reason or "rejected"), false)
            end
            jump.shot_attempted, combat.pulse_at = true, now
            jump.skill_id = can_skill and skill_id or nil
            return "running", "jump_attacking"
        end
        if jump.dispatched and not combat.pulse_at then
            local retreat = jump.direction == "right" and "left" or "right"
            local sign = retreat == "right" and 1 or -1
            -- Releasing direction does not stop existing momentum; include it in the clearance.
            local clearance = velocity and velocity.x and math.max(30, math.abs(velocity.x) * 0.60 + 16)
            local safe = clearance and world.monsters_complete == true and (mob.x - character.x) * sign < 0
                and clear_landing_strip(graph, jump.platform, character.x, character.y, jump.y, sign,
                    clearance, options.threats or world.mobs)
            local steering = safe and retreat or nil
            if jump.steering ~= steering then
                player.move(steering)
                jump.steering = steering
            end
            if steering then return "running", "jump_steering" end
        end
        return "running", "jump_airborne"
    end

    if character.platform == nil or mob.platform == nil then
        return finish("failed", "target_platform_unreachable", true)
    end
    local perch = not defensive and options.perch
    local cross_shot = mob.platform ~= character.platform and (perch or shot and range_status == "inside")
    if perch then
        local spot = perch.spot
        local changed = combat.perch ~= perch
        if changed then
            if mover and mover.status == "running" then move.stop(mover) end
            player.skill(nil)
            combat.moving, combat.action, combat.facing_direction = "perch", nil, nil
            combat.perch_path, combat.perch_walked = perch.path, nil
        end
        combat.perch = perch
        if mover and combat.moving == "perch" and mover.status == "running" then
            local status, reason = move.step(mover, ctx, world)
            if status == "failed" then return finish(status, reason or "move_failed", true) end
            return "running", "moving_to_perch"
        end
        local reason
        if shot then
            if range_status ~= "inside" then reason = range_reason end
        else
            reason = cross_range(character, mob, graph, min_range, attack_range)
        end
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
    elseif not shot and attack_mode ~= "melee" and state.bot and state.bot.behavior_kind == "hunt" and mob.platform ~= character.platform then
        return finish("failed", defensive and "defense_out_of_range" or "range_blocked", false)
    end
    local platform = graph and graph.platforms and graph.platforms[mob.platform]
    local close_claw = claw and mob.platform == character.platform and horizontal_distance < min_range
        and not (combat.moving == "cross_platform" and mover and mover.status == "running")
    if not shot and attack_mode ~= "melee" and not claw and state.bot and state.bot.behavior_kind == "hunt" and platform
        and mob.platform == character.platform and platform.right - platform.left < min_range + 60 then
        return finish("failed", "narrow_platform", true)
    end
    local jump_shot = close_claw and horizontal_distance >= CLAW_JUMP_MIN_RANGE
    local held_ground_attack = combat.action ~= nil
    if close_claw then
        if not combat.pulse_at then clear_attack() end
        if character.on_ground ~= true or observed.on_rope == true then
            settle_pulse(false)
            return "running", "jump_wait_ground"
        end
    end
    if (close_claw and not jump_shot) or (not shot and attack_mode ~= "melee" and not claw
        and mob.platform == character.platform and distance(character, mob) < min_range
        and not (combat.moving == "cross_platform" and mover and mover.status == "running")) then
        if not claw then player.skill(nil) end
        if defensive then return finish("failed", "defense_too_close", false) end
        combat.action, combat.skill_id, combat.facing_direction = nil, nil, nil
        local direction = mob.x > character.x and "left" or "right"
        local available = 0
        local source = graph and graph.platforms and graph.platforms[character.platform]
        if source then
            available = direction == "left" and character.x - source.left or source.right - character.x
            for i = 1, #(graph.walls or {}), 3 do
                local x, top, bottom = graph.walls[i], graph.walls[i + 1], graph.walls[i + 2]
                if top <= character.y and bottom >= character.y - (graph.model and graph.model.stand_height or 40)
                    and (direction == "left" and x <= character.x or direction == "right" and x >= character.x) then
                    available = math.min(available, math.abs(character.x - x))
                end
            end
        end
        local threshold = math.min(40, min_range / 2)
        if not source or available < threshold then
            io_module.event(ctx, "combat/retreat_blocked", {reason = source and "insufficient_space" or "platform_unavailable",
                platform = character.platform, retreat_distance = available, target_distance = distance(character, mob)})
            return finish("failed", "retreat_blocked", true)
        end
        if not mover then return finish("failed", "mover_unavailable", true) end
        if combat.moving ~= "retreat" or mover.status ~= "running" or combat.retreat_direction ~= direction then
            local destination = character.x + (direction == "left" and -threshold or threshold)
            local ok, err = move.set_path(mover, {{kind = "walk", from = character.platform, to = character.platform,
                x = character.x, destination = destination, rise = 0}})
            if not ok then return finish("failed", err or "no_path", true) end
            settle_pulse(false)
            combat.moving, combat.retreat_direction, combat.retreat_shot = "retreat", direction, nil
        end
        local status, reason = move.step(mover, ctx, world)
        if status == "failed" then
            io_module.event(ctx, "combat/retreat_blocked", {reason = reason or "move_failed", platform = character.platform,
                retreat_distance = available, target_distance = distance(character, mob)})
            return finish("failed", "retreat_blocked", true)
        end
        local can_throw = false
        if claw and status == "running" and observed.action_idle == true and not observed.attacking
            and facing == direction then
            local sign = direction == "left" and -1 or 1
            for _, other in ipairs(world.mobs or {}) do
                if other.active == true and other.platform == character.platform
                    and (other.hp_percent == nil or other.hp_percent > 0) and (other.hp == nil or other.hp > 0) then
                    local ahead = (other.x - character.x) * sign
                    if ahead >= 0 and ahead < min_range then can_throw = false; break end
                    if ahead >= min_range and ahead <= math.min(available, attack_range) then can_throw = true end
                end
            end
        end
        settle_pulse(can_throw)
        if can_throw and not held_ground_attack and not combat.retreat_shot then
            local accepted, rejection = submit_attack()
            if accepted == false then
                return finish("failed", "combat_action_" .. tostring(rejection or "rejected"), false)
            end
            combat.retreat_shot, combat.pulse_at = true, now
            return "running", "retreat_shooting"
        end
        return "running", "retreating"
    end
    settle_pulse(false)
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
        if defensive then return finish("failed", "defense_out_of_range", false) end
        if not mover or not state.graph then return finish("failed", "no_path", true) end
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
    local target_distance = claw and not cross_shot and horizontal_distance or distance(character, mob)
    if combat.moving == "retreat" then
        if mover and mover.status == "running" then move.stop(mover) end
        combat.moving, combat.progress_at, combat.retreat_shot = nil, now, nil
    end
    if now - combat.progress_at >= 3 then
        if defensive then return finish("failed", "defense_no_progress", false) end
        if not shot and not combat.repositioned and not cross_shot then
            if not mover or type(mover) ~= "table" then
                return finish("failed", "mover_unavailable", true)
            end
            local destination = mob.x + (character.x <= mob.x and 30 or -30)
            local set, set_error = move.set_path(mover, {{
                kind = "walk", from = character.platform, to = character.platform,
                x = character.x, destination = destination, rise = 0,
            }})
            if not set then return finish("failed", set_error or "no_path", true) end
            combat.repositioned, combat.progress_at = true, now
            combat.moving = "reposition"
            local status, reason = move.step(mover, ctx, world)
            if status == "failed" then return finish("failed", reason or "move_failed", true) end
            if status == "done" then combat.moving = nil end
            return "running", "reposition"
        end
        io_module.event(ctx, "combat_no_progress", {object_id = mob.object_id, template_id = mob.template_id})
        return finish("failed", "no_progress", true)
    end

    local approach_range = attack_mode == "melee" and not claw and 60 or attack_range
    if shot and range_status == "unknown" then
        player.move(nil)
        return "running", range_reason
    end
    if shot and range_status ~= "inside" or not shot and not jump_shot and target_distance > approach_range then
        if claw and combat.action then clear_attack() end
        if defensive then return finish("failed", "defense_out_of_range", false) end
        if not mover or type(mover) ~= "table" then return finish("failed", "mover_unavailable", true) end
        local move_target = mob.object_id
        if combat.moving ~= "approach" or combat.move_target ~= move_target or mover.status ~= "running" then
            local destination = mob.x
            if shot then
                local point = hunt_range.approach(shot, character, mob, platform, world, options.threats)
                if not point then
                    emit_low(ctx, "combat/attack_stance_unavailable", {reason = range_reason, object_id = mob.object_id})
                    return finish("failed", "attack_stance_unavailable", true)
                end
                destination = point.x
            end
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

    if combat.moving == "approach" or combat.moving == "reposition" then
        if mover and mover.status == "running" then move.stop(mover) end
        combat.moving, combat.move_target, combat.facing_direction = nil, nil, nil
        player.skill(nil)
    end

    if claw and (character.on_ground ~= true or observed.on_rope == true) then
        clear_attack()
        return "running", "jump_wait_ground"
    end
    local takeoff_velocity = jump_shot and observed.physics and observed.physics.velocity
    local vx = takeoff_velocity and takeoff_velocity.x
    local sign = dx > 0 and 1 or -1
    local setup = combat.jump_setup
    local model = observed.movement
    if jump_shot and vx and model and model.model == "v17_normal_continuous_v1" and model.max_speed
        and model.max_jump_height and world.monsters_complete == true and facing then
        local retreat = direction == "left" and "right" or "left"
        if not setup and horizontal_distance <= 60 and horizontal_distance + 24 < attack_range
            and vx * sign >= -20 then
            setup = {started_at = now, direction = direction}
            combat.jump_setup = setup
        end
        if setup then
            local clearance = math.max(model.max_speed, math.abs(vx)) * 0.66 + 16
            local clear = setup.direction == direction and horizontal_distance < attack_range - 16
                and clear_landing_strip(graph, character.platform, character.x, character.y - model.max_jump_height - 12,
                    character.y, -sign, clearance, options.threats or world.mobs)
            if not setup.finished and clear and now - setup.started_at < 0.22
                and vx * sign > -0.82 * model.max_speed then
                player.move(retreat)
                return "running", "jump_building_space"
            end
            setup.finished = true
            setup.blocked = not clear
        end
    elseif not jump_shot then
        combat.jump_setup = nil
    elseif setup then
        setup.finished, setup.blocked = true, true
    end
    if defensive and facing ~= direction then return finish("failed", "defense_wrong_facing", false) end
    local observed_turn = claw or cross_shot
    if shot and shot.effects[1].facing ~= "independent" then
        if facing ~= "left" and facing ~= "right" then
            player.move(nil)
            return "running", "facing_unknown"
        end
        if facing ~= direction then
            player.move(direction)
            return "running", "facing"
        end
    elseif not shot and ((observed_turn and facing ~= nil and facing ~= direction)
        or combat.facing_direction ~= direction) then
        combat.facing_direction = direction
        if not defensive and not (observed_turn and facing == direction) then
            if observed_turn and combat.action then clear_attack() end
            player.move(direction)
            return "running", "facing"
        end
    end
    if shot and options.target_templates then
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
    end
    player.move(nil)
    if shot and shot.weapon_id and (character.attack_profile.move_action ~= 4 or observed.action_idle ~= true) then
        clear_attack()
        return "running", "attack_stance_settling"
    end
    if vx and (vx * sign > 12 or setup and setup.blocked and math.abs(vx) > 12) then
        -- Ground braking is much faster than trying to reverse unsafe momentum in the air.
        return "running", "jump_wait_brake"
    end

    if attack_mode ~= "melee" or claw then
        if attack_mode == "skill" and character.max_mp and character.max_mp > 0
            and (character.mp or 0) / character.max_mp < 0.2 then
            emit_low(ctx, "combat/mp_low", {mp = character.mp, max_mp = character.max_mp})
        end
        local ammo_id = tonumber(config.ammo_item_id) or 2060000
        local ammo_low = tonumber(config.ammo_low) or 50
        local ammo_count = count_item(ctx, ammo_id)
        if ammo_count ~= nil and ammo_count < ammo_low then
            emit_low(ctx, "combat/ammo_low", {item_id = ammo_id, count = ammo_count, low = ammo_low})
        end
    end
    if jump_shot then
        local accepted, reason = player.jump()
        if accepted == false then
            return finish("failed", "combat_action_" .. tostring(reason or "rejected"), false)
        end
        combat.star_jump = {target = mob, started_at = now, y = character.y, direction = direction,
            platform = character.platform, map_id = world.map_id, scene_generation = world.scene_generation}
        return "running", "jump_launching"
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
