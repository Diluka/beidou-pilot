-- 同台起落的战斗跳跃。只给出机会和出手窗口，不控制方向、按跳或攻击槽。
local terrain = require("lib.terrain")
local M = { margin = 16 }

function M.equipped(inventory, weapon)
    if not inventory or inventory.status ~= "ok" or not inventory.checksums_valid then return false end
    for _, item in ipairs(inventory.equipped or {}) do
        if item.slot == -11 then return item.item_id == weapon end
    end
    return false
end

-- 平地普通跳按角色当前跳高和水平速度估完整去程；角色上方还有落脚层时不承诺回原台。
function M.grounded(graph, c, target, world, facing, moving)
    local v = c.physics and c.physics.velocity
    local height = c.movement and c.movement.max_jump_height
    if
        not graph
        or not graph.walls
        or not height
        or height <= 0
        or not v
        or not v.x
        or v.y ~= 0
        or c.on_ground ~= true
        or c.physics.on_ground == false
        or c.on_rope ~= false
        or c.action_idle ~= true
        or c.attacking
        or not c.hp
        or c.hp <= 0
        or not c.x
        or not c.y
        or world.ready ~= true
        or not world.map_id
        or not world.scene_generation
        or world.monsters_complete ~= true
        or not world.mobs
        or not target
        or not target.object_id
        or target.object_id <= 0
        or target.active == false
        or (target.hp_percent and target.hp_percent <= 0)
        or not target.attack_rect
        or not target.x
        or not target.y
        or facing ~= (target.x > c.x and "right" or "left")
    then
        return nil, "jump_unavailable"
    end
    local run, end_x = nil, c.x
    if v.x ~= 0 then
        local speed = c.movement.max_speed
        if not moving or not speed or speed <= 0 or v.x * (facing == "right" and 1 or -1) < 0.99 * speed then
            return nil, "jump_unavailable"
        end
        run = true
        end_x = c.x + v.x * 2 * math.sqrt(height / 1000)
    end
    local index = terrain.platform_at(graph, c.x, c.y, 12)
    if not index then return nil, "jump_layer" end
    local low, high = math.min(c.x, end_x) - M.margin, math.max(c.x, end_x) + M.margin
    if not terrain.flat_strip(graph.platforms[index], low, high) then return nil, "jump_edge" end
    local top = c.y - height - 1
    for i, platform in ipairs(graph.platforms) do
        if i ~= index and platform.left <= high and platform.right >= low then
            local b = platform.segments
            for j = 1, #b, 4 do
                if
                    b[j] <= high
                    and b[j + 1] >= low
                    and math.min(b[j + 2], b[j + 3]) <= c.y
                    and math.max(b[j + 2], b[j + 3]) >= top
                then
                    return nil, "jump_ceiling"
                end
            end
        end
    end
    for i = 1, #graph.walls, 3 do
        local x = graph.walls[i]
        if
            x >= math.min(low, target.x)
            and x <= math.max(high, target.x)
            and graph.walls[i + 1] < c.y
            and graph.walls[i + 2] >= top - graph.model.stand_height
        then
            return nil, "jump_wall"
        end
    end
    return index, nil, run
end

-- 行动号与移动确认必须来自同一跳。提交后下一拍撤下，不能等落地再重放。
function M.resume(jump, world, move, target, env, window)
    if jump.sent then return "released" end
    local c = world.character
    if not target or target.active == false or env.now - jump.start > 0.35 or not move then return end
    if move.jump_id ~= jump.id then
        if c.on_ground and move.can_redirect ~= false then return "waiting_launch" end
        return
    end
    if move.phase ~= "jump_throw" or move.target_id ~= jump.target_id then return end
    if c.physics and c.physics.on_ground ~= nil and c.physics.on_ground ~= c.on_ground then return end
    if c.attack_profile and c.attack_profile.weapon_id ~= jump.shot.weapon_id then return end
    local ok, why = window(c, target, jump, world, env.facing())
    if not ok then return why == "waiting_rise" and why or nil end
    if M.equipped(world.inventory_info, jump.shot.weapon_id) then return "attack" end
end

return M
