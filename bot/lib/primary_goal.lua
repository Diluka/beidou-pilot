-- Session-independent transition logic. The caller owns persistence, publication,
-- executor lifecycle and confirmation that old input has actually been released.
local M = {}
local kinds = {idle = true, hunt = true, follow = true, navigate = true, quest = true, supply = true}

function M.new()
    return {generation = 0, intent = {kind = "idle"}, status = "waiting_release", stopped = false}
end

function M.request(state, goal)
    assert(type(goal) == "table" and kinds[goal.kind], "invalid primary goal")
    state.generation = state.generation + 1
    state.intent = goal
    state.status = "waiting_release"
    state.stopped = false
    state.last_outcome = nil
    return state.generation
end

function M.release_confirmed(state, generation)
    if generation ~= state.generation or state.stopped or state.status ~= "waiting_release" then return false end
    state.status = "ready"
    return true
end

function M.result(state, generation, outcome)
    if generation ~= state.generation or state.stopped
        or (state.status ~= "ready" and state.status ~= "transaction_unknown") then return false end
    assert(outcome == "completed" or outcome == "failed" or outcome == "cancelled" or outcome == "unknown",
        "invalid outcome")
    if outcome == "unknown" then
        state.status = "transaction_unknown"
    else
        state.generation = state.generation + 1
        state.intent = {kind = "idle"}
        state.status = "waiting_release"
        state.last_outcome = outcome
    end
    return true
end

function M.stop(state)
    state.generation = state.generation + 1
    state.stopped = true
    state.status = "stopped"
end

return M
