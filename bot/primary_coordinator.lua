-- @tick.gear 1
local goal = require("lib.primary_goal")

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
            memory.executor, memory.intent_owner = previous.executor_session_id, previous.executor_session_id
            memory.request_id = previous.request_id
        end
    end
    local primary = memory.primary
    local fact = context.shared.read("bot.primary_executor")
    if not memory.executor and fact then memory.executor = fact.session_id end
    local executor = memory.executor
    if executor then
        local execution = context.tick.session_status(executor)
        if execution and execution.status == "running" and fact and fact.session_id == executor then
            local observed = fact.value
            local request_id = observed.request_id
            local changed = executor ~= memory.intent_owner or observed.kind ~= primary.intent.kind
                or observed.target ~= primary.intent.target or request_id and request_id ~= memory.request_id
            if changed then
                goal.request(primary, {kind = observed.kind, target = observed.target})
                memory.intent_owner, memory.request_id = executor, request_id
            end
            if observed.status == "transaction_unknown" then
                primary.status = "transaction_unknown"
            elseif primary.status == "transaction_unknown" then
                -- This report comes from the callback that just cleared the
                -- now-settled transaction. Its release is not committed yet.
                primary.status = "waiting_release"
            elseif primary.status == "waiting_release" and ((request_id == nil and observed.kind ~= "idle")
                or execution.control_released and not (changed and request_id)) then
                goal.release_confirmed(primary, primary.generation)
            end
        elseif execution and execution.status ~= "running" and execution.control_released then
            if execution.reason == "stopped" then
                goal.stop(primary)
            else
                local unresolved = primary.status == "transaction_unknown"
                goal.request(primary, {kind = "idle"})
                primary.last_outcome = execution.status
                if unresolved then primary.status = "transaction_unknown"
                else goal.release_confirmed(primary, primary.generation) end
            end
            memory.executor, memory.request_id = nil, nil
        elseif primary.status ~= "stopped" and primary.status ~= "transaction_unknown" then
            primary.status = "waiting_release"
        end
    elseif context.tick.control_release_pending == false then
        -- After a coordinator restart the previous writer may already be gone.
        -- Without a session ID, first rule out a native release still draining.
        goal.release_confirmed(primary, primary.generation)
    end
    local projection = {
        kind = primary.intent.kind,
        target = primary.intent.target,
        character_id = context.game.character and context.game.character.id,
        generation = primary.generation,
        status = primary.status,
        last_outcome = primary.last_outcome,
        executor_session_id = memory.executor,
        request_id = memory.request_id,
    }
    local ok, reason = context.shared.publish("bot.primary_goal", projection, 3000, "role")
    if ok then return projection end
    if reason ~= "shared_role_unavailable" then return "failed", reason end
end

return {main = main, context = {}}
