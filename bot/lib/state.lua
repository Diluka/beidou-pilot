local defaults = require("defaults")
local M = {}
local allowed_modes = {recover = true, idle = true, follow = true, hunt = true, dead = true, travel = true,
    retreat = true, supply_hold = true}

local function read_values(path)
    local values = {}
    local file = io.open(path, "r")
    if not file then return nil end
    for line in file:lines() do
        local key, value = line:match("^([%w_]+)=(.*)$")
        if key then values[key] = value end
    end
    file:close()
    return values
end

function M.new()
    local config = {}
    for key, value in pairs(defaults) do config[key] = value end
    local configured = read_values((M.bot_root or "/work/bot") .. "/config.conf") or {}
    for key, value in pairs(defaults) do
        local raw = configured[key]
        if raw ~= nil then
            if type(value) == "string" then
                config[key] = raw
            else
                config[key] = tonumber(raw) or value
            end
        end
    end
    local checkpoint = read_values((M.bot_root or "/work/bot") .. "/checkpoint.conf")
    local valid_checkpoint = checkpoint ~= nil
        and allowed_modes[checkpoint.mode] ~= nil
        and (checkpoint.map_id == nil or tonumber(checkpoint.map_id) ~= nil)
    if valid_checkpoint and checkpoint.target and checkpoint.target == "" then valid_checkpoint = false end
    local checkpoint_error
    if not valid_checkpoint then checkpoint_error = "checkpoint_invalid_or_missing" end

    return {
        -- R1f-2b：phase 存业务阶段（recover/travel/retreat/supply_hold/dead），
        -- 行为模式由 command 事实投影；mode 字段仅作派生投影缓存。
        phase = "recover",
        behavior_kind = "idle",
        mode = "recover",
        target = nil,
        config = config,
        last_command = nil,
        last_error = checkpoint_error,
        checkpoint = valid_checkpoint and checkpoint or nil,
        started_at = os.clock(),
    }
end

-- R1f-2b：mode 是 phase（业务阶段）与 behavior_kind（命令行为）的派生投影。
function M.project_mode(state)
    state.mode = state.phase or state.behavior_kind or "idle"
    return state.mode
end

function M.apply(state, command)
    if type(command) ~= "table" or type(command.kind) ~= "string" then
        return false, "invalid_command"
    end
    if command.kind == "status" then
        state.last_command = command.kind
        return true
    elseif command.kind == "follow" then
        local target = command.target
        if not target or target == "" then return false, "target_required" end
        state.target = target
        state.phase, state.behavior_kind = nil, "follow"
    elseif command.kind == "move" then
        -- quick move 期间保留旧的 follow/travel 业务阶段，完成后主控转回 idle。
        state.phase = command.move_kind == "map" and "travel" or "follow"
        state.behavior_kind = "idle"
        state.target = command.move_kind == "map" and nil
            or (command.move_kind .. ":" .. command.target)
        state.path = nil
    elseif command.kind == "hunt" then
        state.phase, state.behavior_kind, state.target = nil, "hunt", nil
    elseif command.kind == "stay" or command.kind == "stop" then
        if not state.player then return false, "player_unavailable" end
        local ok, reason = state.player.stop("owned")
        if not ok then return false, reason or "player_stop_failed" end
        state.phase, state.behavior_kind, state.target, state.path = nil, "idle", nil, nil
    elseif command.kind == "supply" then
        if state.supply_requested or state.supply_inflight then return false, "supply_busy" end
        state.supply_requested = command.id
    elseif command.kind == "travel" then
        -- Summon: walk the route written by the bridge, then follow the caller.
        state.phase = "travel"
        state.target = command.target
        state.path = nil
    else
        return false, "unknown_kind"
    end
    state.last_command = command.kind
    state.last_error = nil
    M.project_mode(state)
    return true
end

function M.transition(state, mode, reason)
    if not allowed_modes[mode] then return false, "invalid_mode" end
    if mode == "idle" or mode == "hunt" or mode == "follow" then
        state.phase, state.behavior_kind = nil, mode
    else
        state.phase = mode
    end
    M.project_mode(state)
    state.transition_reason = reason
    if mode ~= "recover" then state.last_error = nil end
    return true
end

return M
