-- 行为相位（lib.hunt_phase / lib.follow_phase）的离线驱动夹具（R5）。
--
-- R5 删除主控的 idle/hunt/follow 行为直连回退后，这些相位只由插件主机会话执行。
-- 本夹具复刻主控仍保留的框架准备段（世界观察 → 场景代次清理 → 地形图重建 →
-- 平台投影 → mover 创建/清理闭包），让相位的离线契约测试继续直接驱动它们。
-- 与 bot/legacy/main.lua 的对应段落保持同步：主控删除/新增准备步骤时同步这里。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local io_module = require("lib.io")
local world_module = require("lib.world")
local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local loot = require("legacy.lib.loot")
local combat = require("legacy.lib.combat")
local hunt_phase = require("legacy.lib.hunt_phase")
local follow_phase = require("legacy.lib.follow_phase")
local M = {}

local function prepare(context)
    local memory = context.state
    local player = context.game.player
    memory.bot.player = memory.bot.player or player
    local world = assert(world_module.observe(context), "phase frame requires a world observation")
    local scene = context.scene
    local terrain_scene = scene and scene.terrain
    local generation = world.scene_generation
    local function abort_sweep()
        if memory.mover and memory.mover.loot and memory.mover.loot.sweep then
            loot.step(context, world, {sweep_abort = true}, memory.mover)
        end
    end
    local function cancel_combat()
        if memory.combat or (memory.idle_guard and memory.idle_guard.action == "combat") then
            combat.step(context, world, nil, memory.mover)
        end
    end
    local mode = memory.bot.phase or memory.bot.behavior_kind or "idle"
    if memory.follow_rope_exit and (memory.graph_generation ~= generation or mode ~= "follow") then
        player.move(nil)
        player.jump(false)
        memory.follow_rope_exit = nil
    end
    if memory.graph_generation ~= generation then
        cancel_combat()
        abort_sweep()
        if memory.mover then move.stop(memory.mover) end
        memory.hunt_action, memory.hunt_drop, memory.hunt_patrol = nil, nil, nil
        memory.idle_guard, memory.idle_rope_exit = nil, nil
        memory.loot_abandoned, memory.loot_abandoned_scope = nil, nil
        memory.blocked, memory.hunt_failures = nil, nil
        memory.graph, memory.mover, memory.path_target, memory.follow_unreachable = nil, nil, nil, nil
        memory.graph_generation, memory.graph_attempt_generation, memory.mover_attempt_generation = nil, nil, nil
        memory.hunt_retry_at = nil
    end
    if generation ~= nil and memory.graph_generation ~= generation
        and memory.graph_attempt_generation ~= generation
        and terrain_scene and terrain_scene.status == "available" then
        memory.graph_attempt_generation = generation
        local graph, graph_error = terrain.build(terrain_scene.navigation)
        if graph then
            shortcut.attach(graph, world.map_id, terrain_scene.portals)
            memory.graph = graph
            memory.graph_generation = generation
        elseif graph_error ~= "not_implemented" then
            memory.bot.last_error = graph_error or "terrain_build_failed"
            io_module.event(context, "error", {reason = memory.bot.last_error})
        end
    end
    local tolerance = terrain_scene and terrain_scene.navigation and terrain_scene.navigation.model
        and terrain_scene.navigation.model.stand_height
    if memory.graph and world.character then
        local function set_platform(entity)
            if entity and entity.x ~= nil and entity.y ~= nil then
                entity.platform = terrain.platform_at(memory.graph, entity.x, entity.y, tolerance)
            end
        end
        set_platform(world.character)
        set_platform(world.owner)
        for _, mob in ipairs(world.mobs or {}) do set_platform(mob) end
        for _, drop in ipairs(world.drops or {}) do set_platform(drop) end
    end
    local function ensure_mover()
        if memory.mover then return memory.mover end
        if memory.mover_attempt_generation == generation then return nil end
        memory.mover_attempt_generation = generation
        local mover, mover_error = move.new(memory.graph)
        memory.mover = mover
        if not mover and mover_error and mover_error ~= "not_implemented" then
            memory.bot.last_error = mover_error
            io_module.event(context, "error", {reason = mover_error})
        end
        return memory.mover
    end
    return {
        world = world,
        terrain_ready = world.ready and terrain_scene and terrain_scene.status == "available"
            and memory.graph ~= nil and memory.graph_generation == generation,
        ensure_mover = ensure_mover,
        abort_sweep = abort_sweep,
        cancel_combat = cancel_combat,
        metric_call = function() end,
        tolerance = tolerance,
    }
end

-- 驱动一帧 hunt 相位（等价于插件主机会话每帧执行 hunt_resident 的 run_tick 准备段）。
-- 与主控原来的行为直连一致：地形未就绪时只清理战斗输入，不进入行为相位。
function M.hunt(context)
    local frame = prepare(context)
    if not frame.terrain_ready then frame.cancel_combat(); return nil, frame end
    return hunt_phase.step(context, frame.world, frame.ensure_mover, frame.abort_sweep,
        frame.cancel_combat, frame.metric_call), frame
end

-- 驱动一帧 follow 相位（等价于插件主机会话每帧执行 follow_resident 的 run_tick 准备段）。
function M.follow(context)
    local frame = prepare(context)
    if not frame.terrain_ready then return nil, frame end
    return follow_phase.step(context, frame.world, frame.ensure_mover, frame.tolerance), frame
end

return M
