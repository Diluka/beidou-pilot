-- 低补给时只交接到玩家可站、地面怪不可达的平台，不在绳索上报告安全。
local terrain = require("lib.terrain")
local refuge = require("lib.refuge")
local M = {}

function M.find(ctx, world, graph)
    local current = world.character.platform
    if not current or world.character.on_ground ~= true then return nil, "platform_unknown" end
    local spawns = ctx.scene.terrain.monster_spawns
    if not spawns then return nil, "terrain_unavailable" end
    local risk = refuge.ranged_risk(graph, spawns, world.mobs)
    if not risk then return nil, "monster_unlocated" end
    local safe = {}
    for platform, rank in pairs(risk) do
        if rank == 1 then safe[platform] = true end
    end
    if safe[current] then return {platform = current, path = {}} end
    if not next(safe) then return nil, "no_safe_platform" end
    local movement = ctx.game.character.movement or {}
    local path, _, platform = terrain.plan(graph, current, nil, {
        target_platforms = safe, speed = movement.max_speed, max_jump_height = movement.max_jump_height,
    })
    if not path or not platform then return nil, "no_safe_platform" end
    local floor = graph.platforms[platform]
    local x = (floor.left + floor.right) / 2
    return {platform = platform, path = path, x = x, y = refuge.height_at(floor, x)}
end

return M
