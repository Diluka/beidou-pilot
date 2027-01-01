-- 高处目标能在地面解决就不跳。强力攻击与普攻的动作候选不同，跳砍只授权普攻。
local terrain = require("lib.terrain")
local range = require("lib.hunt_range")
local jump = require("lib.combat.vertical_jump")
local M = { name = "jump_swing", skill_id = 0 }

-- 普攻最多选一个对象。目标须落入全部候选动作框，其他怪连可能替选也要排除。
local function clear_swing(shot, stance, target, world, face)
    if not range.overlaps(shot, stance, target.attack_rect, face) then return false end
    local found = false
    for _, mob in ipairs(world.mobs) do
        if mob.active ~= false then
            if mob.object_id == target.object_id then
                if found then return false end
                found = true
            elseif range.may_overlap(shot, stance, mob, face) then
                return false
            end
        end
    end
    return found
end

function M.grounded(graph, c, target, world, facing)
    local index, why, run = jump.grounded(graph, c, target, world, facing, true)
    if not index then return nil, why end
    if target.y >= c.y or not target.can_fly and not terrain.platform_at(graph, target.x, target.y, 12) then
        return nil, "jump_layer"
    end
    local shot = range.query(nil, c, world.inventory_info)
    if not shot.weapon_id or shot.effects[1].evidence ~= "melee_action_rectangle" then return nil, "jump_weapon" end
    if range.overlaps(shot, c, target.attack_rect, facing) then return nil, "jump_ground_attack" end

    -- 按普通跳跃的 30ms 物理步预选初升或高位机会。跑跳若在同一横坐标走过去也能打，就不跳。
    local apex = math.sqrt(c.movement.max_jump_height / 1000)
    local vx = c.physics.velocity.x
    for t = 0.03, math.min(apex, 0.35), 0.03 do
        local x = c.x + vx * t
        local stance = { x = x, y = c.y - 1000 * t * (2 * apex - t) }
        if
            clear_swing(shot, stance, target, world, facing)
            and not (run and range.overlaps(shot, { x = x, y = c.y }, target.attack_rect, facing))
        then
            return index, nil, run, shot
        end
    end
    return nil, "jump_target"
end

function M.can_start(graph, c, target, selected, world, facing)
    local index, why, run, shot = M.grounded(graph, c, target, world, facing)
    if not index then return nil, why end
    if
        selected
        and (
            selected.projection_only
            or selected.weapon_id ~= shot.weapon_id
            or range.overlaps(selected, c, target.attack_rect, facing)
        )
    then
        return nil, "jump_ground_attack"
    end
    return {
        x = c.x,
        y = c.y,
        hp = c.hp,
        platform = index,
        direction = facing,
        target_id = target.object_id,
        map_id = world.map_id,
        scene_generation = world.scene_generation,
        graph = graph,
        shot = shot,
        far_x = shot.effects[1].geometry.far_x,
        run = run,
        travel = run and math.abs(c.physics.velocity.x) * 2 * math.sqrt(c.movement.max_jump_height / 1000),
    }
end

function M.window(c, target, launch, world, facing)
    if
        world.ready ~= true
        or world.map_id ~= launch.map_id
        or world.scene_generation ~= launch.scene_generation
        or world.monsters_complete ~= true
        or not world.mobs
        or not target
        or target.object_id ~= launch.target_id
        or target.active == false
        or (target.hp_percent and target.hp_percent <= 0)
        or not target.attack_rect
        or not target.x
        or not target.y
        or target.y >= launch.y
        or facing ~= launch.direction
        or not target.can_fly and not terrain.platform_at(launch.graph, target.x, target.y, 12)
        or c.on_rope ~= false
        or c.action_idle ~= true
        or c.attacking
        or not c.hp
        or c.hp < launch.hp
        or not c.x
        or not c.y
    then
        return false, "jump_interrupted"
    end
    local sign = facing == "right" and 1 or -1
    local dx = (c.x - launch.x) * sign
    if
        (target.x - c.x) * sign <= 0
        or (launch.run and (dx < 0 or dx > launch.travel + jump.margin))
        or (not launch.run and math.abs(dx) > 1)
    then
        return false, "jump_interrupted"
    end
    if c.on_ground == true then return false, "waiting_rise" end
    local v = c.physics and c.physics.velocity
    if
        c.on_ground ~= false
        or not v
        or not v.y
        or v.y > 0
        or not v.x
        or c.y >= launch.y
        or (launch.run and v.x * sign <= 0)
        or (not launch.run and v.x ~= 0)
    then
        return false, "jump_window_closed"
    end
    if not clear_swing(launch.shot, c, target, world, facing) then return false, "waiting_rise" end
    return true
end

function M.resume(launch, world, move, target, env) return jump.resume(launch, world, move, target, env, M.window) end

return M
