-- @tick.gear 2
-- @tick.budget_ms 100
--
-- 在当前位置所在场景内计算安全平台，并移动到最近的玩家可达安全平台。
-- 安全定义与 idle 防御共用 lib.refuge：平台内没有当前活动怪物，且怪物从
-- 当前平台出发只能同平台行走或向下掉落，无法到达目标平台。本脚本不使用
-- 绳上避险兜底；到达安全平台或确认当前平台安全后结束。

local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local refuge = require("lib.quest.refuge")
local management = require("lib.quest.management")

local function movement_world(context)
    local character = context.game and context.game.character or {}
    local physics = character.physics or {}
    local on_ground = character.on_ground
    if on_ground == nil then on_ground = physics.on_ground end
    local scene = context.scene or {}
    return {
        ready = scene.map_id ~= nil and scene.scene_generation ~= nil,
        map_id = scene.map_id,
        scene_generation = scene.scene_generation,
        character = {x = character.x, y = character.y, on_ground = on_ground},
    }
end

local function log_info(message)
    if game and game.log then game.log("safe_spot:" .. message) end
end

local function release_input(memory)
    if memory.safe_spot_mover and memory.safe_spot_mover.status == "running" then
        move.stop(memory.safe_spot_mover)
    else
        game.player.move(nil)
        game.player.skill(nil)
    end
    memory.safe_spot_mover, memory.safe_spot_target, memory.safe_spot_status = nil, nil, nil
end

local function main(context)
    if management.blocked(context, "refuge") then return "failed", "management_disabled" end
    local memory = context.state
    local scene = context.scene
    local terrain_scene = scene and scene.terrain
    local character = context.game and context.game.character
    local monsters = context.game and context.game.scene and context.game.scene.monsters
    if not terrain_scene or terrain_scene.status ~= "available" or type(monsters) ~= "table"
        or context.game.scene.monsters_complete ~= true
        or not character or type(character.x) ~= "number" or type(character.y) ~= "number" then
        release_input(memory)
        return "failed", "observation_unavailable"
    end

    local generation = scene.scene_generation
    if memory.safe_spot_generation ~= generation then
        if memory.safe_spot_mover and memory.safe_spot_mover.status == "running" then release_input(memory) end
        memory.safe_spot_generation, memory.safe_spot_graph = generation, nil
        memory.safe_spot_mover, memory.safe_spot_target, memory.safe_spot_status = nil, nil, nil
    end
    if not memory.safe_spot_graph then
        local graph, reason = terrain.build(terrain_scene.navigation)
        if not graph then return "failed", reason or "terrain_unavailable" end
        shortcut.attach(graph, scene.map_id, terrain_scene.portals)
        memory.safe_spot_graph = graph
    end
    local graph = memory.safe_spot_graph
    local world = {
        character = {
            x = character.x, y = character.y, on_ground = character.on_ground,
            platform = terrain.platform_at(graph, character.x, character.y, graph.model.stand_height),
        },
        mobs = {},
    }
    for _, mob in ipairs(monsters) do
        local projected = {
            object_id = mob.object_id or mob.id, template_id = mob.template_id or mob.monster_id,
            x = mob.x, y = mob.y, active = mob.active,
        }
        if type(projected.x) == "number" and type(projected.y) == "number" then
            projected.platform = terrain.platform_at(graph, projected.x, projected.y, graph.model.stand_height)
        end
        world.mobs[#world.mobs + 1] = projected
    end

    if memory.safe_spot_status == "moving" and memory.safe_spot_mover then
        local status, reason = move.step(memory.safe_spot_mover, context, movement_world(context))
        if status == "running" then return end
        local target = memory.safe_spot_target
        memory.safe_spot_mover, memory.safe_spot_target, memory.safe_spot_status = nil, nil, nil
        if status == "failed" then
            log_info("move_failed reason=" .. tostring(reason or "movement_failed"))
            return "failed", reason or "movement_failed"
        end
        if not target or world.character.platform ~= target.platform then
            log_info("move_failed reason=landing_mismatch")
            return "failed", "landing_mismatch"
        end
        local verified = refuge.find(context, world, graph)
        if not verified or verified.platform ~= target.platform or #verified.path ~= 0 then
            log_info("move_failed reason=safe_platform_changed")
            return "failed", "safe_platform_changed"
        end
        log_info(string.format("arrived platform=%d x=%.1f y=%.1f", target.platform, character.x, character.y))
        return "done", "arrived_safe"
    end

    local target, reason = refuge.find(context, world, graph)
    if not target then
        log_info(reason or "no_safe_platform")
        return "failed", reason or "no_safe_platform"
    end
    if #target.path == 0 then
        log_info(string.format("already_safe platform=%d x=%.1f y=%.1f",
            target.platform, character.x, character.y))
        return "done", "already_safe"
    end
    local mover = move.new(graph)
    local ok, set_error = move.set_path(mover, target.path)
    if not ok then
        log_info("set_path_failed reason=" .. tostring(set_error))
        return "failed", set_error or "set_path_failed"
    end
    memory.safe_spot_mover, memory.safe_spot_target, memory.safe_spot_status = mover, target, "moving"
    log_info(string.format("moving from=%d to=%d target_x=%.1f target_y=%.1f edges=%d",
        world.character.platform, target.platform, target.x, target.y, #target.path))
end
