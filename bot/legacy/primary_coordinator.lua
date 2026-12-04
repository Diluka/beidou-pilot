-- @tick.gear 1
local goal = require("legacy.lib.primary_goal")
local workflow_roles = {"idle", "navigate", "follow", "hunt", "equipment", "ap", "sp"}

local function main(context)
    local memory = context.state
    if not memory.primary then
        local previous = context.previous_observation
        memory.primary = goal.new()
        if previous then
            memory.primary.intent = {kind = previous.kind, target = previous.target}
            memory.primary.generation = previous.generation
            memory.primary.status = previous.status == "ready" and "waiting_release" or previous.status
            memory.primary.stopped = previous.status == "stopped"
            memory.primary.last_outcome = previous.last_outcome
            local controller = previous.controller_session_id or previous.executor_session_id
            memory.executor, memory.intent_owner = controller, controller
            memory.growth_window, memory.retiring = previous.growth_window, previous.retiring_session_id
            if not memory.retiring and controller and previous.executor_session_id ~= controller then
                memory.retiring = previous.executor_session_id
            end
            memory.scene_generation, memory.request_id = previous.scene_generation, previous.request_id
            memory.portal_authority, memory.portal = previous.portal_authority, previous.portal
            memory.portal_failed, memory.portal_consumed = previous.portal_failed, previous.portal_consumed
        end
    end
    local primary = memory.primary
    -- R1f-2b-2：协调者直接观察主控的 controller_context 事实，不再消费
    -- bot.primary_executor 委派 fact；世界未就绪（无 kind）时视为暂无执行者输入。
    local fact = context.shared.read("bot.controller_context")
    if fact and (type(fact.value) ~= "table" or type(fact.value.kind) ~= "string") then fact = nil end
    if not memory.executor and fact then memory.executor = fact.session_id end
    local executor = memory.executor
    local scene_generation = context.tick.scene_generation
    local function released(id)
        if not id then return true end
        local status = context.tick.session_status(id)
        return status and status.control_released == true
    end
    local authority = memory.portal_authority
    if authority and not memory.portal then
        local status = context.tick.session_status(authority.worker)
        local value = status and status.accepted_return_reason
        local function map_id(n) return type(n) == "number" and n >= 0 and n <= 0xFFFFFFFF and n % 1 == 0 end
        if type(value) == "table" and value.kind == "portal_pending"
            and value.character_id == authority.character_id and value.controller_session_id == authority.controller
            and value.request_id == authority.request_id and map_id(value.source_map_id) and map_id(value.expected_map_id)
            and type(value.deadline) == "number" and value.deadline > 0 and value.deadline < math.huge
            and type(value.scene_generation) == "number" and value.scene_generation > 0
            and value.scene_generation == authority.scene_generation and value.source_map_id == authority.map_id
            and (not memory.portal_consumed or value.deadline ~= memory.portal_consumed.deadline
                or authority.worker ~= memory.portal_consumed.worker) then
            memory.portal = value
        end
    end
    local function retire_delegate()
        memory.retiring = memory.retiring or memory.delegate
        memory.delegate, memory.navigation = nil, nil
    end
    if executor then
        local execution = context.tick.session_status(executor)
        if execution and execution.status == "running" and fact and fact.session_id == executor then
            local observed = fact.value
            local request_id = observed.request_id
            local window = observed.growth_window
            local window_changed = memory.growth_window ~= window
            local delegate = not window and observed.delegate_session_id or nil
            local delegate_status = delegate and context.tick.session_status(delegate)
            if not delegate_status or delegate_status.status ~= "running" then delegate = nil end
            local delegated_transition = memory.delegate ~= delegate
                or delegate and memory.scene_generation ~= scene_generation
            local changed = executor ~= memory.intent_owner or observed.kind ~= primary.intent.kind
                or observed.target ~= primary.intent.target or request_id and request_id ~= memory.request_id
                or delegated_transition or window_changed
            if changed then
                retire_delegate()
                goal.request(primary, {kind = observed.kind, target = observed.target})
                memory.intent_owner, memory.request_id = executor, request_id
                memory.delegate, memory.scene_generation, memory.growth_window = delegate, scene_generation, window
            end
            memory.navigation = delegate and observed.kind == "navigate" and observed or nil
            if observed.status == "transaction_unknown" then
                primary.status = "transaction_unknown"
            elseif primary.status == "transaction_unknown" then
                -- This report comes from the callback that just cleared the
                -- now-settled transaction. Its release is not committed yet.
                primary.status = "waiting_release"
            elseif primary.status == "waiting_release" then
                local delegated = memory.retiring or memory.delegate or delegated_transition or window or window_changed
                local settled = delegated and not changed and execution.control_released and released(memory.retiring)
                    or not delegated and ((request_id == nil and observed.kind ~= "idle")
                    or execution.control_released and not (changed and request_id))
                if settled then
                    memory.retiring = nil
                    goal.release_confirmed(primary, primary.generation)
                end
            end
        elseif execution and execution.status ~= "running" and execution.control_released then
            local just_revoked = memory.delegate ~= nil
            retire_delegate()
            if just_revoked or not released(memory.retiring) then
                if primary.status ~= "transaction_unknown" then primary.status = "waiting_release" end
            else
                if execution.reason == "stopped" then
                    goal.stop(primary)
                else
                    local unresolved = primary.status == "transaction_unknown"
                    goal.request(primary, {kind = "idle"})
                    primary.last_outcome = execution.status
                    if unresolved then primary.status = "transaction_unknown"
                    else goal.release_confirmed(primary, primary.generation) end
                end
                memory.executor, memory.request_id, memory.retiring, memory.growth_window = nil, nil, nil, nil
            end
        elseif primary.status ~= "stopped" and primary.status ~= "transaction_unknown" then
            retire_delegate()
            primary.status = "waiting_release"
        end
    elseif context.tick.control_release_pending == false then
        -- After a coordinator restart the previous writer may already be gone.
        -- Without a session ID, first rule out a native release still draining.
        goal.release_confirmed(primary, primary.generation)
    end
    if primary.status == "stopped" then
        memory.portal, memory.portal_authority, memory.portal_failed = nil, nil, nil
    else
        local portal = memory.portal
        if portal and authority then
            local world = context.game.world
            local actor = context.game.character
            local fresh = world and world.ready and type(world.scene_generation) == "number"
                and type(world.map_id) == "number" and actor and actor.id == portal.character_id
            if fresh and world.scene_generation ~= portal.scene_generation then
                if world.map_id == portal.expected_map_id then
                    memory.portal_consumed = {worker = authority.worker, deadline = portal.deadline}
                    memory.portal = nil
                else
                    memory.portal_failed = true
                end
            elseif context.tick.time and context.tick.time >= portal.deadline then
                memory.portal_failed = true
            end
            local switched = memory.delegate ~= authority.worker or memory.executor ~= authority.controller
                or memory.request_id ~= authority.request_id or primary.generation ~= authority.generation
            if memory.portal_failed then
                primary.status, primary.last_outcome = "transaction_unknown", "portal_result_unconfirmed"
            elseif memory.portal and switched then
                primary.status = "waiting_release"
            end
        elseif memory.portal_failed then
            primary.status, primary.last_outcome = "transaction_unknown", "portal_result_unconfirmed"
        end
        if primary.status == "ready" and memory.delegate and not memory.portal then
            memory.portal_authority = {worker = memory.delegate, controller = memory.executor,
                request_id = memory.request_id, character_id = context.game.character and context.game.character.id,
                scene_generation = scene_generation, map_id = context.game.world and context.game.world.map_id,
                generation = primary.generation}
        end
    end
    local projection = {
        kind = primary.intent.kind,
        target = primary.intent.target,
        character_id = context.game.character and context.game.character.id,
        generation = primary.generation,
        status = primary.status,
        last_outcome = primary.last_outcome,
        controller_session_id = memory.executor,
        executor_session_id = memory.delegate or memory.executor,
        scene_generation = scene_generation,
        request_id = memory.request_id,
        growth_window = memory.growth_window,
    }
    local navigation = memory.navigation
    if navigation then
        projection.move_kind, projection.deadline, projection.route_path = navigation.move_kind, navigation.deadline,
            navigation.route_path
    end
    local ok, reason = context.shared.publish("bot.primary_goal", projection, 3000, "role")
    if ok then
        local workflow = projection.kind == "quest" or projection.kind == "supply"
        local request = workflow and context.shared.read("bot.workflow_yield")
        local claim = request and request.session_id == projection.controller_session_id and request.value
        local token = type(claim) == "table" and claim.token
        local authorized = type(token) == "string" and #token == 32 and token:match("^[0-9a-f]+$")
            and (projection.kind == "quest" or projection.kind == "supply") and claim.kind == projection.kind
            and claim.request_id ~= nil and claim.request_id == projection.request_id
            and projection.status == "ready" and not projection.growth_window
            and projection.executor_session_id == projection.controller_session_id
            and claim.character_id == projection.character_id and claim.scene_generation == scene_generation
            and type(claim.survival) == "string" and context.tick.control_release_pending == false
            and not memory.portal and not memory.retiring and released(projection.controller_session_id)
        local permit
        if authorized then
            local survival = context.tick.session_status(claim.survival)
            if survival and survival.status == "running" and survival.control_released == true then
                permit = {token = token, controller = projection.controller_session_id, survival = claim.survival}
                for _, role in ipairs(workflow_roles) do
                    local id = claim[role]
                    if id then
                        if type(id) ~= "string" or not released(id) then permit = nil; break end
                        permit[role] = id
                    end
                end
            end
        end
        local allow_input = permit and claim.allow_input == true
        if allow_input or memory.workflow_input then
            local accepted = context.shared.publish("bot.workflow_input", allow_input and permit or false, 500, "scene")
            if accepted then memory.workflow_input = allow_input == true end
            if accepted and allow_input then projection.workflow_token = token end
        end
        if permit then
            permit.token = nil
            projection.workflow_members = permit
        end
        -- The worker fact stays flat. Managed observer recovery stores the
        -- private structured receipt in its accepted return value instead.
        projection.portal_authority, projection.portal = memory.portal_authority, memory.portal
        projection.portal_failed, projection.portal_consumed = memory.portal_failed, memory.portal_consumed
        projection.retiring_session_id = memory.retiring
        return projection
    end
    if reason ~= "shared_role_unavailable" then return "failed", reason end
end

return {main = main, context = {}}
