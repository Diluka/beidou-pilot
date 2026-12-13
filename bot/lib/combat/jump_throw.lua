-- 只判定原地跳镖。Movement 独占跳跃，Combat 只在本次授权后的初升窗口出手。
local terrain = require("lib.terrain")
local range = require("lib.hunt_range")
local M = {skill_id = 4001344}

-- #614：同层重叠时不跳；第一步约 13px 时拒绝，初升 20px 已有出镖样本。
local MIN_GAP, MAX_GAP = 20, 80
local MIN_RISE, MAX_RISE = 20, 40
local MARGIN = 16

local function close(c, target, facing)
    if not target or not target.object_id or target.object_id <= 0 or target.active == false or target.can_fly or not target.attack_rect
        or (target.hp_percent and target.hp_percent <= 0) or not target.x or not target.y then return false end
    local dx = target.x - c.x
    return math.abs(dx) >= MIN_GAP and math.abs(dx) <= MAX_GAP and facing == (dx > 0 and "right" or "left")
end

-- 跳镖不带方向惯性。上方有可落脚层时可能跳到另一层，不能把它当成战斗原地跳。
function M.grounded(graph, c, target, world, facing)
    local profile = c.attack_profile
    local v = c.physics and c.physics.velocity
    local height = c.movement and c.movement.max_jump_height
    if not graph or not graph.walls or not height or height < MIN_RISE or not v or v.x ~= 0 or v.y ~= 0
        or c.on_ground ~= true or c.on_rope ~= false or c.action_idle ~= true or c.attacking
        or not c.hp or c.hp <= 0 or not profile or profile.weapon_id ~= 1472061
        or profile.family ~= "swordOL" or profile.action_set ~= 7 or world.ready ~= true or not world.map_id
        or not world.scene_generation or world.monsters_complete ~= true or not close(c, target, facing) then
        return nil, "jump_unavailable"
    end
    local index = terrain.platform_at(graph, c.x, c.y, 12)
    if not index or terrain.platform_at(graph, target.x, target.y, 12) ~= index
        or math.abs(target.y - c.y) > 12 then return nil, "jump_layer" end
    local low, high = c.x - MARGIN, c.x + MARGIN
    if terrain.platform_at(graph, low, c.y, 12) ~= index or terrain.platform_at(graph, high, c.y, 12) ~= index then
        return nil, "jump_edge"
    end
    local top = c.y - height - 1
    for i, platform in ipairs(graph.platforms) do
        if i ~= index and platform.left <= high and platform.right >= low then
            local b = platform.segments
            for j = 1, #b, 4 do
                if b[j] <= high and b[j+1] >= low and math.min(b[j+2], b[j+3]) <= c.y
                    and math.max(b[j+2], b[j+3]) >= top then return nil, "jump_ceiling" end
            end
        end
    end
    for i = 1, #graph.walls, 3 do
        local x = graph.walls[i]
        if x >= math.min(low, target.x) and x <= math.max(high, target.x)
            and graph.walls[i+1] < c.y and graph.walls[i+2] >= top - graph.model.stand_height then
            return nil, "jump_wall"
        end
    end
    return index
end

-- 仅使用已核实的单一近端投射带；另一只可被替选的怪、无框或重叠落点均拒绝。
local function unique(shot, c, target, world, facing, floor_y)
    if world.monsters_complete ~= true or not world.mobs then return false end
    local found = false
    for _, mob in ipairs(world.mobs) do
        if mob.active ~= false then
            local r = mob.attack_rect
            if not r or not r.left or not r.right or not r.top or not r.bottom
                or r.left >= r.right or r.top >= r.bottom then return false end
            if mob.object_id == target.object_id then
                if found or not range.may_overlap(shot, c, mob, facing) then return false end
                found = true
            else
                local left, right = r.left - c.x, r.right - c.x
                if facing == "left" then left, right = -right, -left end
                if range.may_overlap(shot, c, mob, facing)
                    or (left < MARGIN and right > -MARGIN and r.bottom > floor_y - 70 and r.top < floor_y) then
                    return false
                end
                for _, box in ipairs(shot.effects[1].geometry.melee_guard) do
                    if left < box[3] and right > box[1] and r.top - c.y < box[4] and r.bottom - c.y > box[2] then
                        return false
                    end
                end
            end
        end
    end
    return found
end

function M.can_start(graph, c, target, shot, world, facing, terrain_query)
    local effect = shot and shot.effects and shot.effects[1]
    local g = effect and effect.geometry
    if not g or shot.action ~= "skill" or shot.skill_id ~= M.skill_id or shot.weapon_id ~= 1472061
        or g.kind ~= "forward_bands" or not g.melee_guard or not g.far_x or not terrain_query then
        return nil, "jump_skill"
    end
    local platform, why = M.grounded(graph, c, target, world, facing)
    if not platform then return nil, why end
    local rising = {x = c.x, y = math.min(c.y, target.y) - MIN_RISE}
    if not unique(shot, c, target, world, facing, c.y) or not unique(shot, rising, target, world, facing, c.y) then
        return nil, "jump_target"
    end
    -- 地面射线只授权起跳，不能作为空中射线或命中凭证。
    if terrain_query(shot.skill_id, target.object_id, facing, g.far_x) ~= true then return nil, "jump_terrain" end
    return {x = c.x, y = c.y, hp = c.hp, platform = platform, direction = facing, target_id = target.object_id,
        map_id = world.map_id, scene_generation = world.scene_generation, far_x = g.far_x, graph = graph, shot = shot}
end

function M.window(c, target, launch, world, facing)
    if world.ready ~= true or world.map_id ~= launch.map_id or world.scene_generation ~= launch.scene_generation
        or world.monsters_complete ~= true or not close(c, target, facing) or target.object_id ~= launch.target_id
        or facing ~= launch.direction or c.on_rope ~= false or c.action_idle ~= true or c.attacking
        or not c.hp or c.hp < launch.hp or math.abs(c.x - launch.x) > 1 or math.abs(target.y - launch.y) > 12
        or terrain.platform_at(launch.graph, target.x, target.y, 12) ~= launch.platform then
        return false, "jump_interrupted"
    end
    if c.on_ground == true then return false, "waiting_rise" end
    local v = c.physics and c.physics.velocity
    local rise = launch.y - c.y
    if c.on_ground ~= false or not v or not v.y or v.y >= 0 or v.x ~= 0 or rise > MAX_RISE then
        return false, "jump_window_closed"
    end
    if rise < MIN_RISE or target.y - c.y < MIN_RISE then return false, "waiting_rise" end
    -- 猪猪、木妖的实测：已离地 26～35px 时目标仍压着挥击框，原版拒绝双飞斩、
    -- 不消耗飞镖。等到本拍既脱离挥击又在投射带内；错过窗口则放弃本跳。
    local r = target.attack_rect
    local left, right = r.left - c.x, r.right - c.x
    if facing == "left" then left, right = -right, -left end
    if left < MARGIN then return false, "jump_too_close" end
    for _, box in ipairs(launch.shot.effects[1].geometry.melee_guard) do
        if left < box[3] and right > box[1] and r.top - c.y < box[4] and r.bottom - c.y > box[2] then
            return false, "waiting_rise"
        end
    end
    if not unique(launch.shot, c, target, world, facing, launch.y) then return false, "jump_target" end
    return true
end

-- 只有本次战斗起跳能在初升出手；按当拍装备、库存和目标重新确认。
function M.resume(jump, world, move, target, env)
    local c = world.character
    if jump.sent then return "released" end
    if not target or target.active == false or env.now - jump.start > 0.35 or not move then return end
    if move.jump_id ~= jump.id then
        if c.on_ground and move.can_redirect ~= false then return "waiting_launch" end
        return
    end
    if move.phase ~= "jump_throw" or move.target_id ~= jump.target_id then return end
    local ok, why = M.window(c, target, jump, world, env.facing())
    if not ok then return why == "waiting_rise" and why or nil end
    local inventory = world.inventory_info
    if not inventory or inventory.status ~= "ok" or not inventory.checksums_valid
        or not c.mp or c.mp < jump.shot.mp_cost then return end
    for _, equipped in ipairs(inventory.equipped or {}) do
        if equipped.slot == -11 and equipped.item_id == jump.shot.weapon_id then
            for _, item in ipairs(inventory.items or {}) do
                if item.item_id // 1000 == 2070 and item.quantity >= 2 then return "attack" end
            end
        end
    end
end

return M
