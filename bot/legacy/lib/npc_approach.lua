-- 按精确地图和 NPC 模板 ID 使用保守地形策略接近目标；调用方负责后续原生 GUI 交互。
local move = require("lib.move")
local target = require("lib.target")
local terrain = require("lib.terrain")
local world_module = require("lib.world")

local M = {}
local INTERACTION_DISTANCE = {shop = 100, quest = 200}

local function load_target(path, label)
    local file = io.open(path, "r")
    if not file then return nil, label .. "_target_missing" end
    local values = {}
    for line in file:lines() do
        local key, value = line:match("^([%w_]+)=(.*)$")
        if not key or values[key] ~= nil then file:close(); return nil, label .. "_target_invalid" end
        values[key] = value
    end
    file:close()
    local map_id, npc_id = tonumber(values.map_id), tonumber(values.npc_id)
    if not map_id or map_id <= 0 or map_id % 1 ~= 0
        or not npc_id or npc_id <= 0 or npc_id % 1 ~= 0 then
        return nil, label .. "_target_invalid"
    end
    return {map_id = map_id, npc_id = npc_id}
end

function M.run(context, config_path, label)
    local player = context.game.player
    local function fail(reason)
        player.stop()
        return "failed", reason
    end
    local maximum_distance = INTERACTION_DISTANCE[label]
    if not maximum_distance then return fail("invalid_interaction_label") end
    local configured, config_error = load_target(config_path, label)
    if not configured then return fail(config_error) end
    local world = world_module.observe(context)
    if not world.ready or world.map_id ~= configured.map_id then return fail("wrong_" .. label .. "_map") end
    if label == "quest" and (type(world.scene_generation) ~= "number" or world.scene_generation <= 0) then
        return fail("scene_identity_unknown")
    end
    local scene = context.scene
    local terrain_scene = scene and scene.terrain
    if not scene or not scene.instance_id or not terrain_scene or terrain_scene.status ~= "available" then
        return fail("terrain_unavailable")
    end
    local character = world.character
    if not character or type(character.x) ~= "number" or type(character.y) ~= "number" then
        return fail("character_position_unknown")
    end
    local state = context.state
    local target_identity = "npc:" .. tostring(configured.npc_id)
    if state.bot and state.bot.target ~= target_identity then return fail(label .. "_target_changed") end
    state.bot = state.bot or {target = target_identity}
    if state.npc_generation and state.npc_generation ~= world.scene_generation then return fail("scene_changed") end
    state.npc_generation = world.scene_generation
    state.npc_started = state.npc_started or context.tick.time
    if context.tick.time - state.npc_started > 30 then return fail(state.npc_wait_reason or "walk_timeout") end
    if not state.graph then
        local graph, reason = terrain.build(terrain_scene.navigation)
        if not graph then return fail(reason or "terrain_unavailable") end
        state.graph = graph
    end
    character.platform = terrain.platform_at(state.graph, character.x, character.y, state.graph.model.stand_height)
    if not character.platform
        and not (character.on_ground == false and state.npc_navigation and state.npc_navigation.moving) then
        return fail("character_platform_unknown")
    end
    state.npc_navigation = state.npc_navigation or {
        generation = world.scene_generation,
        map_id = world.map_id,
        instance_id = scene.instance_id,
        started = context.tick.time,
        drop_policy = "conservative",
        interaction_distance = label == "quest" and maximum_distance or nil,
    }
    if label == "quest" and state.npc_navigation.instance_id ~= scene.instance_id then
        return fail("scene_changed")
    end
    local function interaction_reached()
        local npcs = context.game.scene.npcs
        if type(npcs) ~= "table" then
            return false, label == "quest" and state.npc_navigation.object_id and "npcs_unavailable" or nil
        end
        local matches = {}
        for _, npc in ipairs(npcs) do
            if npc.template_id == configured.npc_id then matches[#matches + 1] = npc end
        end
        if #matches > 1 then return false, "npc_identity_not_unique" end
        if #matches == 0 then
            return false, label == "quest" and state.npc_navigation.object_id and "target_disappeared" or nil
        end
        local npc = matches[1]
        if type(npc.object_id) ~= "number" or npc.object_id <= 0
            or type(npc.x) ~= "number" or type(npc.y) ~= "number" then
            return false, "npc_identity_unknown"
        end
        if state.npc_navigation.object_id and state.npc_navigation.object_id ~= npc.object_id then
            return false, "npc_identity_changed"
        end
        state.npc_navigation.object_id = npc.object_id
        local dx, dy = character.x - npc.x, character.y - npc.y
        -- 商店对齐宿主 100px 二次门禁；任务对齐原生 talk 的 200px 门禁。
        -- 两条原生路径仍会重验精确 object/template 和 InputIdle。
        return character.on_ground == true and dx * dx + dy * dy <= maximum_distance * maximum_distance,
            nil, npc
    end
    local reached, identity_error, npc = interaction_reached()
    if identity_error then return fail(identity_error) end
    if label == "quest" then
        -- A walk can open a scripted talk window before reaching ordinary talk
        -- range. Start from a proven closed window and hand off without clicking.
        local dialog = context.game.dialog
        if dialog and dialog.dialog_open == true then
            if state.npc_navigation.moving and npc and dialog.npc_id == configured.npc_id
                and dialog.focused_talk_dialog_open == true and dialog.registered_talk_dialog_open == true
                and dialog.registered_talk_count == 1 then
                player.stop()
                return "done", "target_dialog_opened"
            end
            return fail("dialog_blocks_quest_approach")
        end
        if not dialog or not (dialog.dialog_open == false or (dialog.dialog_open == nil
            and dialog.script_dialog_open == false and dialog.focused_talk_dialog_open == false
            and dialog.registered_talk_dialog_open == false and dialog.registered_talk_count == 0)) then
            return fail("dialog_state_unavailable")
        end
    end
    if reached then player.stop(); return "done" end
    local status, reason = target.step(
        context,
        world,
        state.npc_navigation,
        "npc",
        tostring(configured.npc_id),
        function()
            if not state.mover then state.mover = move.new(state.graph) end
            return state.mover
        end
    )
    reached, identity_error = interaction_reached()
    if identity_error then return fail(identity_error) end
    if reached then
        player.stop()
        return "done"
    end
    if status == "arrived" then state.npc_wait_reason = "outside_" .. label .. "_interaction_range" end
    if status == "wait" then
        if label == "quest" and (reason == "interaction_stand_unavailable" or reason == "no_path"
            or reason == "no_path:drop_rejected_unproven" or reason == "target_position_changed"
            or state.mover and state.mover.status == "failed") then
            return fail(reason)
        end
        state.npc_wait_reason = reason
    end
end

return M
