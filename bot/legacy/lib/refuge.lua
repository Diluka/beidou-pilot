local terrain = require("lib.terrain")
local refuge = require("lib.refuge")
local M = {ranged_risk = refuge.ranged_risk}

function M.find(ctx, world, graph, options)
    options = options or {}
    local character = world and world.character
    if
        not character
        or type(character.x) ~= "number"
        or type(character.y) ~= "number"
        or type(character.platform) ~= "number"
    then
        return nil, "platform_unknown"
    end
    if type(graph) ~= "table" or type(graph.platforms) ~= "table" or type(graph.model) ~= "table" then
        return nil, "terrain_unavailable"
    end

    local movement = ctx and ctx.game and ctx.game.character and ctx.game.character.movement or {}
    local speed, max_jump_height = tonumber(movement.max_speed), tonumber(movement.max_jump_height)
    local monsters, unlocated = {}, false
    for _, mob in ipairs(world.mobs or {}) do
        if mob.active ~= false and type(mob.x) == "number" and type(mob.y) == "number" then
            local platform = mob.platform or terrain.platform_at(graph, mob.x, mob.y, graph.model.stand_height)
            monsters[#monsters + 1] = { x = mob.x, y = mob.y, platform = platform }
            if not platform then unlocated = true end
        end
    end
    if #monsters == 0 then return nil, "not_wild" end

    local failed = options.failed or {}
    local preferred = options.preferred
    local defer_platform = preferred and preferred.kind == "rope" and options.allow_rope ~= false
    local platform_current, platform_targets, platform_target_data
    local function plan_platform()
        if not platform_targets or not next(platform_targets) then return end
        local path, _, selected = terrain.plan(graph, character.platform, nil, {
            blocked = options.blocked or {},
            speed = speed,
            max_jump_height = max_jump_height,
            target_platforms = platform_targets,
        })
        if path and selected then
            local target = platform_target_data[selected]
            return { kind = "platform", platform = selected, x = target.x, y = target.y, path = path }
        end
    end
    if not unlocated then
        local adjacency, reachable, queue = {}, {}, {}
        for from, source in ipairs(graph.platforms) do
            adjacency[from] = {}
            for to, target in ipairs(graph.platforms) do
                if from ~= to and refuge.drops_to(source, target, graph.model) then
                    adjacency[from][#adjacency[from] + 1] = to
                end
            end
        end
        for _, mob in ipairs(monsters) do
            if not reachable[mob.platform] then
                reachable[mob.platform] = true
                queue[#queue + 1] = mob.platform
            end
        end
        local cursor = 1
        while cursor <= #queue do
            local platform = queue[cursor]
            cursor = cursor + 1
            for _, target in ipairs(adjacency[platform] or {}) do
                if not reachable[target] then
                    reachable[target] = true
                    queue[#queue + 1] = target
                end
            end
        end
        if
            preferred
            and preferred.kind == "platform"
            and graph.platforms[preferred.platform]
            and not reachable[preferred.platform]
            and not failed["platform:" .. tostring(preferred.platform)]
        then
            return preferred
        end
        platform_targets, platform_target_data = {}, {}
        for index, platform in ipairs(graph.platforms) do
            local key = "platform:" .. tostring(index)
            if not reachable[index] and not failed[key] then
                local x = (platform.left + platform.right) / 2
                if index == character.platform then
                    platform_current = {
                        kind = "platform",
                        platform = index,
                        x = x,
                        y = refuge.height_at(platform, x),
                        path = {},
                    }
                else
                    platform_targets[index] = true
                    platform_target_data[index] = { x = x, y = refuge.height_at(platform, x) }
                end
            end
        end
        if not defer_platform then
            if platform_current then return platform_current end
            local target = plan_platform()
            if target then return target end
        end
    end
    if options.allow_rope == false then return nil, unlocated and "monster_unlocated" or "no_safe_platform" end

    local clearance = tonumber(options.rope_clearance) or math.min(60, graph.model.stand_height)
    local rope_targets, rope_candidates = refuge.rope_candidates(graph, monsters, clearance, failed)
    if preferred and preferred.kind == "rope" and rope_candidates[preferred.rope] then return preferred end
    if defer_platform then
        if platform_current then return platform_current end
        local platform = plan_platform()
        if platform then return platform end
    end
    if #rope_targets > 0 then
        local path, _, selected = terrain.plan(graph, character.platform, nil, {
            blocked = options.blocked or {},
            rope_targets = rope_targets,
            speed = speed,
            max_jump_height = max_jump_height,
        })
        local target = selected and rope_candidates[selected]
        if path and #path > 0 and target then
            target.kind, target.path = "rope", path
            return target
        end
    end
    return nil, unlocated and "monster_unlocated" or "no_refuge"
end

return M
