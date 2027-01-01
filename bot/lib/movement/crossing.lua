-- 单个已授权的普通跨图门户。每次只发一个上键边沿，由移动调度决定是否再靠近和激活。
local terrain = require("lib.terrain")
local M = {}

-- 与原生 WorldPortalIsCrossMap 的入口类型和既有普通门户激活窗口一致。
local ENTRANCE = {[1] = true, [2] = true, [3] = true, [6] = true, [10] = true}

local function matches(leg, portal)
    return portal.name == leg.name and not portal.malformed and ENTRANCE[portal.type]
        and (portal.script == nil or portal.script == "") and portal.target_map_id == leg.to
        and portal.x == leg.x and portal.y == leg.y
end

function M.in_range(character, portal)
    local dy = character.y - portal.y
    return math.abs(character.x - portal.x) < 25 and dy > -100 and dy < 25
end

function M.released(player)
    local status = player.status()
    local slots = status.slots
    -- moving_* 是已提交意图，不能只看 stop 同帧的空草稿。保护撤下后还要等原生确认。
    return not status.moving_x and not status.moving_y and not slots.jump.input_action
        and not slots.move_x.input_action and not slots.move_y.input_action
        and not slots.move_x.protection_releasing and not slots.move_y.protection_releasing
end

function M.prepare(leg, scene, world, graph)
    if scene.map_id ~= leg.from or scene.scene_generation ~= world.scene_generation then
        return nil, "portal_scene_mismatch"
    end
    local match
    for _, portal in ipairs(scene.terrain.portals or {}) do
        if portal.name == leg.name then
            if match then return nil, "portal_ambiguous" end
            match = portal
        end
    end
    if not match then return nil, "portal_missing" end
    if not matches(leg, match) then return nil, "portal_mismatch" end
    local stands = terrain.portal_stands(graph, leg.x, leg.y)
    if not stands[1] then return nil, "portal_stand_unavailable" end
    local stand = stands[1]
    for _, point in ipairs(stands) do
        if point.index == world.character.platform then
            stand = point
            break
        end
    end
    leg.generation = world.scene_generation
    return stand
end

function M.settled(leg, now, vx)
    leg.settling = leg.settling or now
    return now - leg.settling >= 0.15 and (not vx or math.abs(vx) < 1)
end

function M.activate(leg, env, scene, character)
    env.player.stop("owned")
    if not character.on_ground or not M.in_range(character, leg) then return false, "portal_outside_range" end
    local found = false
    for _, portal in ipairs(scene.terrain.portals or {}) do
        if portal.type ~= 0 and portal.x and portal.y and M.in_range(character, portal) then
            if found or not matches(leg, portal) then return false, "portal_activation_ambiguous" end
            found = true
        end
    end
    if not found then return false, "portal_missing" end
    if not M.settled(leg, env.now, env.velocity()) then return true end
    if not env.await_vertical() then return true end
    if not env.player.move("up", "protected") then return false, "portal_input_failed" end
    leg.sent_at = env.now
    leg.releasing = true
    leg.update = character.physics and character.physics.update_id
    leg.settling = nil
    return true
end

-- 转场时场景资料可能先于目标图丢失。落点只读新代次的实际地图，不依赖目标地形。
function M.observe(leg, env, world, started_at)
    local ready = world and world.ready and world.character and type(world.scene_generation) == "number"
        and type(world.map_id) == "number" and world.map_id > 0
    if ready and world.map_id ~= leg.from then
        if world.map_id ~= leg.to then return "failed", "unexpected_destination" end
        if world.scene_generation == leg.generation then return "failed", "portal_result_unconfirmed" end
        if world.character.hp and world.character.hp <= 0 then return "blocked", "character_dead" end
        return "arrived"
    end
    if ready and leg.generation and world.scene_generation ~= leg.generation then
        return "failed", "portal_result_unconfirmed"
    end
    if env.now - started_at >= 120 then
        if leg.sent_at then return "failed", "portal_timeout" end
        return "blocked", "portal_approach_timeout"
    end
    if not ready then return "waiting_observation", "world_unavailable" end
end

return M
