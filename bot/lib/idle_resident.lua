local gate = require("lib.behavior_session")
local world_module = require("lib.world")
local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local idle = require("lib.idle")
local state_module = require("lib.state")
local M = {}

function M.main(context)
    local memory = context.state
    memory.idle_gate = memory.idle_gate or {}
    local world = world_module.observe(context)
    local generation = world and world.ready and world.scene_generation or nil
    -- R1c：idle 会话自主激活。主控不再委派 idle goal；会话读取消 controller_state
    -- 的 mode/busy 与交接 retire 事实决定是否申请租约，收到仲裁 grant 后运行。
    local controller_fact = context.shared and context.shared.read("bot.controller_state")
    local controller = controller_fact and controller_fact.value
    local busy = type(controller) == "table" and controller.busy == true
    local controller_mode = type(controller) == "table" and controller.mode or nil
    local retire_fact = context.shared and context.shared.read("bot.behavior_retire")
    local retiring = type(retire_fact) == "table" and type(retire_fact.value) == "table"
        and retire_fact.value.idle == context.tick.script_id
    local enabled = not busy and not retiring and controller_mode == "idle"
    return gate.autonomous(context, memory.idle_gate, "idle", generation, enabled, function()
        if not memory.bot then
            memory.bot_root = context.bot_root or "/work/bot"
            state_module.bot_root = memory.bot_root
            memory.bot = state_module.new()
            memory.bot.player = context.game.player
        end
        local scene = context.scene and context.scene.terrain
        if memory.idle_scene_generation ~= generation then
            memory.idle_scene_generation = generation
            memory.graph, memory.graph_generation, memory.graph_attempt_generation = nil, nil, nil
            memory.mover, memory.mover_attempt_generation, memory.idle_guard, memory.idle_rope_exit = nil, nil, nil, nil
        end
        if not memory.graph and memory.graph_attempt_generation ~= generation and scene and scene.status == "available" then
            memory.graph_attempt_generation = generation
            local graph = terrain.build(scene.navigation)
            if graph then
                shortcut.attach(graph, world.map_id, scene.portals)
                memory.graph, memory.graph_generation = graph, generation
            end
        end
        if not memory.graph then
            context.game.player.stop("owned")
            return "waiting", "terrain_unavailable"
        end
        local tolerance = scene and scene.navigation and scene.navigation.model and scene.navigation.model.stand_height
        local function project(entity)
            if entity and entity.x ~= nil and entity.y ~= nil then
                entity.platform = terrain.platform_at(memory.graph, entity.x, entity.y, tolerance)
            end
        end
        project(world.character)
        project(world.owner)
        for _, entity in ipairs(world.mobs or {}) do project(entity) end
        for _, entity in ipairs(world.drops or {}) do project(entity) end
        local character, exit = world.character, memory.idle_rope_exit
        if exit then
            local landing = character and character.on_ground == true and terrain.platform_at(memory.graph, character.x, character.y, memory.graph.model and memory.graph.model.stand_height)
            if world.map_id ~= exit.map_id or generation ~= exit.scene_generation or landing or context.tick.time - exit.started >= 8 then
                context.game.player.move(nil)
                memory.idle_rope_exit = nil
                if not landing then memory.idle_guard, memory.mover, memory.mover_attempt_generation = nil, nil, nil end
            elseif character.on_ground == true then
                context.game.player.move(nil)
                return "waiting", "rope_landing"
            else
                context.game.player.jump(false)
                context.game.player.move(nil, "x")
                context.game.player.move("up")
                return "running", "leaving_rope"
            end
        end
        local function ensure_mover()
            if memory.mover then return memory.mover end
            if memory.mover_attempt_generation == generation then return nil end
            memory.mover_attempt_generation = generation
            memory.mover = move.new(memory.graph)
            return memory.mover
        end
        return idle.step(context, world, memory.graph, ensure_mover)
    end, function()
        memory.graph, memory.graph_generation, memory.graph_attempt_generation = nil, nil, nil
        memory.mover, memory.mover_attempt_generation, memory.idle_guard, memory.idle_rope_exit = nil, nil, nil, nil
        memory.combat, memory.blocked, memory.idle_scene_generation = nil, nil, nil
    end)
end
return M
