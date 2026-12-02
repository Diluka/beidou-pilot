-- Match the goal before running any strategy. Each authorization creates a
-- private phase; retirement discards that phase, never another worker's inputs.
-- T4.3 R1d: M.autonomous_entry lets a resident decide activation from
-- controller_state instead of waiting for the controller's goal delegation.
local gate = require("lib.behavior_session")
local state = require("lib.state")
local world_module = require("lib.world")
local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local M = {}

local function leave(context, memory, hooks)
    if hooks and memory.field_phase then hooks.leave(context, memory.field_phase) end
    memory.field_phase = nil
end

-- 委派与自主激活共用的执行体：goal 为 nil 时按自主激活运行；request 是插件
-- 自己维护的自主目标（R1e follow 用 target 标识跟随对象），report 只在委派
-- 路径带 generation 供主控核对。
local function run_tick(context, kind, step, hooks, goal, generation, request)
    local memory = context.state
    local phase = memory.field_phase
    if not phase then
        state.bot_root = context.bot_root or "/work/bot"
        phase = {bot_root = state.bot_root, bot = state.new()}
        phase.bot.mode, phase.bot.player = kind, context.game.player
        memory.field_phase = phase
    end
    if goal then
        phase.bot.target, phase.controller, phase.request_id = goal.target, goal.controller_session_id, goal.request_id
    elseif request then
        phase.bot.target, phase.controller, phase.request_id = request.target, request.controller, request.request_id
    else
        phase.bot.target, phase.controller, phase.request_id = nil, nil, nil
    end
    local frame = setmetatable({state = phase}, {__index = context})
    local world = world_module.observe(frame)
    local function report(result)
        result = result or {}
        if goal then result.generation = goal.generation end
        result.error = phase.bot.last_error
        context.shared.publish("bot.field." .. kind, result, 1000, "role")
        return "running"
    end
    if hooks and world.ready and hooks.before_terrain(frame, world, memory) then return report() end
    local scene = context.scene and context.scene.terrain
    if not world.ready or world.scene_generation ~= generation or not scene or scene.status ~= "available" then
        context.game.player.stop("owned")
        return "waiting", "terrain_unavailable"
    end
    if not phase.graph then
        local graph, reason = terrain.build(scene.navigation)
        if not graph then return "waiting", reason end
        shortcut.attach(graph, world.map_id, scene.portals)
        phase.graph, phase.graph_generation = graph, generation
    end
    local tolerance = phase.graph.model and phase.graph.model.stand_height
    local function project(entity)
        if entity and entity.x ~= nil and entity.y ~= nil then
            entity.platform = terrain.platform_at(phase.graph, entity.x, entity.y, tolerance)
        end
    end
    project(world.character)
    project(world.owner)
    for _, entity in ipairs(world.mobs or {}) do project(entity) end
    for _, entity in ipairs(world.drops or {}) do project(entity) end
    local function ensure_mover()
        if not phase.mover and not phase.mover_attempted then
            phase.mover_attempted = true
            phase.mover = move.new(phase.graph)
        end
        return phase.mover
    end
    return report(step(frame, world, ensure_mover, tolerance))
end

local function generation_of(context)
    local native = context.game.world
    local actor = context.game.character
    return native and native.ready and actor and actor.hp and actor.hp > 0 and native.scene_generation or nil
end

local function retired(context, kind)
    local retire = context.shared.read("bot.behavior_retire")
    return type(retire) == "table" and type(retire.value) == "table"
        and retire.value[kind] == context.tick.script_id
end

function M.main(context, kind, step, hooks)
    local memory = context.state
    memory.field_gate = memory.field_gate or {}
    local generation = generation_of(context)
    return gate.step(context, memory.field_gate, kind, generation, function(goal)
        return run_tick(context, kind, step, hooks, goal, generation)
    end, function() leave(context, memory, hooks) end)
end

-- 自主激活：是否运行由 lib.behavior_session.autonomous_enabled 读取
-- bot.controller_state / bot.behavior_retire 决定，不再等待主控 goal 委派。
function M.autonomous_main(context, kind, step, hooks, enabled, request)
    local memory = context.state
    memory.field_gate = memory.field_gate or {}
    local generation = generation_of(context)
    return gate.autonomous(context, memory.field_gate, kind, generation, enabled, function()
        return run_tick(context, kind, step, hooks, nil, generation, request)
    end, function() leave(context, memory, hooks) end)
end

function M.entry(context, kind, step, hooks)
    local active, status = M.main(context, kind, step, hooks)
    local retire = context.shared.read("bot.behavior_retire")
    local primary = retire and context.shared.read("bot.primary_goal")
    if primary and primary.session_id == "resident-primary-goal" and primary.value.kind == "supply"
        and primary.value.controller_session_id == retire.session_id and retire.value[kind] == context.tick.script_id then
        local self = context.tick.session_status(context.tick.script_id)
        if not active and self and self.control_released == true then return "done", "supply_handoff" end
    end
    return active, status
end

function M.autonomous_entry(context, kind, step, hooks)
    local active, status = M.autonomous_main(context, kind, step, hooks,
        gate.autonomous_enabled(context, kind))
    if retired(context, kind) then
        local self = context.tick.session_status(context.tick.script_id)
        if not active and self and self.control_released == true then return "done", "supply_handoff" end
    end
    return active, status
end

return M
