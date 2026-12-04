-- T4.3 R1e-2：navigate 会话按主控发布的 `bot.navigate_request` 自主激活并执行
-- quick move / 地图绑定回图，不再等待 `bot.primary_goal` 委派。请求用主控递增的
-- `nav_generation` 作为门禁代际：跳图时场景代次会变化，但请求代次不变，会话因此
-- 不会被地图切换撤销；请求 id 变化才撤销并换新 epoch/request_id。
-- 结果按请求 id 发布 `bot.navigate_result`，主控按 id 消费；会话缺席时主控保留
-- 直接 travel/target 回退（见 bot/legacy/main.lua）。
local gate = require("legacy.lib.behavior_session")
local world_module = require("lib.world")
local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local target = require("lib.target")
local travel = require("legacy.lib.travel")
local events = require("lib.io")
local portal = require("legacy.lib.behavior_portal")
local M = {}

local kinds = {map = true, bound = true, npc = true, point = true}

-- 只读取并校验主控请求；未知/不完整请求按缺失处理，保守不激活，并给出原因
-- 供限频审计（避免请求事实结构变化时静默卡住）。
local function read_request(context)
    if type(context) ~= "table" or type(context.shared) ~= "table" then return nil, "shared_unavailable" end
    local fact = context.shared.read("bot.navigate_request")
    local request = fact and fact.value
    if type(request) ~= "table" then return nil, nil end
    if type(request.id) ~= "string" or request.id == "" then return nil, "invalid_id" end
    if type(request.nav_generation) ~= "number" or request.nav_generation % 1 ~= 0 then
        return nil, "invalid_nav_generation"
    end
    if not kinds[request.kind] then return nil, "invalid_kind" end
    if request.target == nil then return nil, "missing_target" end
    if request.kind ~= "bound" and type(request.deadline) ~= "number" then
        return nil, "missing_deadline"
    end
    local character = context.game and context.game.character
    if type(request.character_id) == "number"
        and (not character or character.id ~= request.character_id) then
        return nil, "character_mismatch"
    end
    local retire = context.shared.read("bot.behavior_retire")
    if type(retire) == "table" and type(retire.value) == "table"
        and retire.value.navigate == context.tick.script_id then return nil, "retired" end
    return request
end

local function release_stage(state)
    state.navigate_request = nil
    state.graph, state.mover = nil, nil
end

function M.main(context)
    local state = context.state
    state.navigate_gate = state.navigate_gate or {}
    local world = world_module.observe(context)
    local scene_generation = world and world.ready and world.scene_generation or nil
    if world and world.character and world.character.hp and world.character.hp <= 0 then
        scene_generation = nil
    end
    local request, invalid_reason = read_request(context)
    local now = tonumber(context.tick and context.tick.time) or 0
    if invalid_reason then
        if not state.navigate_invalid_at or now - state.navigate_invalid_at >= 1 then
            state.navigate_invalid_at = now
            events.event(context, "navigate/request_invalid", {reason = invalid_reason})
        end
    else
        state.navigate_invalid_at = nil
    end
    if request then
        state.navigate_last_request = request
        state.navigate_missing_at = nil
    elseif state.navigate_last_request and state.navigate_last_request.id ~= state.navigate_finished_id then
        -- 跳图加载或宿主抖动可能让主控发布中断超过事实 TTL；短时间内沿用最近
        -- 请求保持租约与 travel 进度，避免在传送途中撤销后从新地图重放失败。
        state.navigate_missing_at = state.navigate_missing_at or now
        if now - state.navigate_missing_at < 5 then
            request = state.navigate_last_request
        end
    end
    local finished = request ~= nil and state.navigate_finished_id == request.id
    local enabled = request ~= nil and not finished
    local generation = request and request.nav_generation or 0

    local function run()
        local id = request.id
        local function finish(status, reason)
            context.game.player.stop("owned")
            state.navigate_finished_id = id
            state.navigate_last_request = nil
            state.navigate_missing_at = nil
            state.navigate_request = nil
            state.graph, state.mover = nil, nil
            events.event(context, "navigate/result", {
                request_id = id,
                kind = request.kind,
                status = status,
                reason = reason,
                map_id = world and world.map_id or nil,
                scene_generation = scene_generation,
            })
            context.shared.publish("bot.navigate_result", {
                request_id = id,
                kind = request.kind,
                status = status,
                reason = reason,
                map_id = world and world.map_id or nil,
                scene_generation = scene_generation,
            }, 3000, "role")
            return "finished"
        end
        -- 世界观察暂缺（跳图加载等）：保留租约与进行中的 travel，等待恢复。
        if type(world) ~= "table" or not world.ready or scene_generation == nil then
            context.game.player.stop("owned")
            return "waiting"
        end
        local request_state = state.navigate_request
        if not request_state or request_state.id ~= id then
            request_state = {id = id, kind = request.kind, target = tostring(request.target),
                route_path = request.route_path, deadline = request.deadline,
                scene = scene_generation, map = world.map_id}
            state.navigate_request = request_state
            state.graph, state.mover = nil, nil
            if request.kind == "map" or request.kind == "bound" then
                local destination = tonumber(tostring(request.target))
                if not destination then return finish("failed", "route_unavailable") end
                if world.map_id == destination then return finish("arrived") end
                local path = request.route_path
                if request.kind == "map" then
                    if not id:match("^[%w_-]+$") or path ~= "/work/bot/routes/" .. id .. ".json" then
                        return finish("failed", "route_unavailable")
                    end
                elseif type(path) ~= "string" or not path:match("^/work/bot/[%w_./-]+$")
                    or path:find("//", 1, true) or ("/" .. path .. "/"):find("/../", 1, true)
                    or ("/" .. path .. "/"):find("/./", 1, true) then
                    return finish("failed", "route_unavailable")
                end
                local legs, route_goal = travel.load_route(path)
                if not legs or route_goal ~= destination then
                    return finish("failed", "route_unavailable")
                end
                -- 事实短暂过期后重新激活时，角色可能已经走到后续地图；按当前地图
                -- 找到对应航点继续，而不是要求从第一条航点重新开始。
                local leg_index
                for index, leg in ipairs(legs) do
                    if leg.map == world.map_id then leg_index = index; break end
                end
                if not leg_index then return finish("failed", "route_unavailable") end
                request_state.travel = travel.new(legs, route_goal)
                request_state.travel.index = leg_index
            elseif request.kind == "npc" or request.kind == "point" then
                state.bot = state.bot or {}
                state.bot.target = request.kind .. ":" .. tostring(request.target)
                request_state.nav = {generation = scene_generation, map_id = world.map_id,
                    instance_id = context.scene and context.scene.instance_id, started = context.tick.time}
            else
                return finish("failed", "invalid_move_kind")
            end
        end
        -- 主控撤销/换请求：结束本次执行；新请求由门禁换新 epoch 重新激活。
        if request_state.kind ~= request.kind
            or request_state.target ~= tostring(request.target)
            or request_state.route_path ~= request.route_path
            or (request.deadline ~= nil and request_state.deadline ~= request.deadline) then
            return finish("failed", "request_changed")
        end
        if request_state.kind ~= "bound" and request.deadline ~= nil
            and context.tick.time >= request.deadline then
            return finish("failed", "move_timeout")
        end
        if request_state.receipt then
            local receipt = request_state.receipt
            if world.scene_generation == receipt.scene_generation or world.map_id ~= receipt.expected_map_id then
                return finish("failed", "portal_result_unconfirmed")
            end
            request_state.receipt = nil
        elseif request_state.kind ~= "map" and request_state.kind ~= "bound"
            and request_state.scene ~= scene_generation then
            return finish("failed", "scene_changed")
        end
        request_state.scene = scene_generation
        if request_state.travel then
            local status, reason, event = travel.step(request_state.travel, context, world)
            portal.record(context, state, request_state.travel, context.tick.script_id, id)
            if event then events.event(context, "travel/" .. event.kind, event) end
            if status == "done" then
                if world.map_id == tonumber(tostring(request.target)) then return finish("arrived") end
                return finish("failed", "destination_unconfirmed")
            elseif status == "failed" then
                return finish("failed", reason or "travel_failed")
            end
            return "running"
        end
        local dialog = context.game.dialog
        if dialog and dialog.dialog_open == true then return finish("failed", "dialog_open") end
        local scene = context.scene and context.scene.terrain
        if not state.graph and scene and scene.status == "available" then
            state.graph = terrain.build(scene.navigation)
            if state.graph then shortcut.attach(state.graph, world.map_id, scene.portals) end
        end
        local character = world.character
        local status, reason = "wait", "terrain_unavailable"
        if state.graph then
            if character and character.x and character.y then
                character.platform = terrain.platform_at(state.graph, character.x, character.y,
                    state.graph.model.stand_height)
            end
            local function ensure_mover()
                if not state.mover then state.mover = move.new(state.graph) end
                return state.mover
            end
            status, reason = target.step(context, world, request_state.nav, request_state.kind,
                tostring(request.target), ensure_mover)
        end
        if status == "wait" and (reason == "terrain_unavailable" or reason == "movement_unavailable"
            or reason == "character_unavailable" or reason == "scene_identity_unknown"
            or reason == "character_platform_unknown" and character.on_ground ~= true) then
            request_state.wait_since = request_state.wait_since or context.tick.time
            if context.tick.time - request_state.wait_since < 5 then
                context.game.player.move(nil)
                context.game.player.jump(false)
                return "waiting"
            end
        else
            request_state.wait_since = nil
        end
        if status == "arrived" then return finish("arrived") end
        if status ~= "moving" then return finish("failed", reason or "target_unavailable") end
        return "running"
    end

    local active, status = gate.autonomous(context, state.navigate_gate, "navigate", generation,
        enabled, run, function() release_stage(state) end)
    return active, portal.reason(context, status)
end

return M
