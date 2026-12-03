-- movement 的 M2 边执行：jumpup / horizontal_jump / drop / downjump。
--
-- 只负责把一条边执行完并报告 done/failed；目标规划、失败重试/临时不可达、
-- 中断恢复由 lib.agent 层的 movement 执行体负责。输入只使用 move 槽。
local terrain = require("lib.terrain")

local M = {}

local ALIGN_TOLERANCE = 6
local SETTLE_MIN = 0.12
local SETTLE_TIMEOUT = 0.8
local LAUNCH_WINDOW = 10
local FLIGHT_TIMEOUT = 6
local DROP_TIMEOUT = 8
local SAMPLE_LIMIT = 16

local JUMP_KINDS = {jumpup = true, horizontal_jump = true}

local function finite(value)
    return type(value) == "number" and value == value and math.abs(value) < math.huge
end

local function platform_at(graph, character, tolerance)
    if not character or character.on_ground ~= true
        or not finite(character.x) or not finite(character.y) then return nil end
    return terrain.platform_at(graph, character.x, character.y, tolerance or 20)
end

local function release(player)
    if player and type(player.move) == "function" then player.move(nil) end
end

local function release_jump(player, state)
    if state.jump_held and player and type(player.jump) == "function" then
        player.jump(false)
    end
    state.jump_held = nil
end

local function sample(state, now, character, velocity)
    if not character then return end
    state.samples = state.samples or {}
    if #state.samples >= SAMPLE_LIMIT then table.remove(state.samples, 1) end
    state.samples[#state.samples + 1] = {
        t = now,
        phase = state.phase,
        x = character.x,
        y = character.y,
        grounded = character.on_ground and 1 or 0,
        vx = velocity,
    }
end

local function fail(state, player, reason)
    release(player)
    release_jump(player, state)
    state.phase = "failed"
    state.reason = reason
    return "failed", reason
end

local function done(state, player)
    release(player)
    release_jump(player, state)
    state.phase = "done"
    return "done"
end

local function runup_start(state)
    local contract = state.contract
    local start = contract.start_x + state.offset * state.sign
    local left, right = contract.corridor_left + 8, contract.corridor_right - 8
    if left > right then return contract.start_x end
    start = math.max(left, math.min(right, start))
    if math.abs(contract.launch_x - start) < 30 then return contract.start_x end
    return start
end

local function setup_jump(state, character, now)
    local edge = state.edge
    local contract = edge.directional_launch
    if type(contract) == "table" and contract.unavailable == nil
        and finite(contract.start_x) and finite(contract.launch_x) then
        state.mode = "runup"
        state.contract = contract
        state.sign = finite(contract.sign) and contract.sign
            or (edge.destination > edge.x and 1 or -1)
        state.runup_start = runup_start(state)
        return
    end
    if edge.kind == "jumpup" and edge.x == edge.destination then
        state.mode = "vertical"
        return
    end
    state.phase = "failed"
    state.reason = "runup_unavailable"
end

function M.new(edge, graph, character, now, options)
    options = options or {}
    local state = {
        edge = edge,
        graph = graph,
        phase = "align",
        phase_at = now or 0,
        started_at = now or 0,
        offset = options.offset or 0,
        status = "running",
    }
    if edge.kind == "drop" or edge.kind == "downjump" then
        state.phase = "align"
    elseif JUMP_KINDS[edge.kind] then
        setup_jump(state, character, now)
    else
        state.phase = "failed"
        state.reason = "unsupported_edge"
    end
    return state
end

local function step_jump(state, now, character, player, velocity)
    local edge = state.edge
    local mode = state.mode
    if state.phase == "align" then
        if character.on_ground ~= true then
            release(player)
            if now - state.started_at > 3 then return fail(state, player, "runup_unavailable") end
            return "running"
        end
        local platform = platform_at(state.graph, character)
        if platform ~= edge.from then return fail(state, player, "source_mismatch") end
        local target = mode == "vertical" and edge.x or state.runup_start
        if not finite(target) then return fail(state, player, "invalid_edge") end
        if math.abs(character.x - target) <= (mode == "vertical" and ALIGN_TOLERANCE or 8) then
            release(player)
            state.phase, state.phase_at = "settle", now
            state.settle_x = character.x
            return "running"
        end
        local direction = character.x < target and "right" or "left"
        if not player.move(direction) then return fail(state, player, "move_rejected") end
        if now - state.started_at > 8 then return fail(state, player, "timeout") end
        return "running"
    end
    if state.phase == "settle" then
        release(player)
        local stable = velocity == nil or (finite(velocity) and math.abs(velocity) < 1)
        if stable and now - state.phase_at >= SETTLE_MIN then
            if mode == "vertical" then
                if not player.jump() then return fail(state, player, "jump_rejected") end
                state.phase, state.phase_at = "flight", now
                state.jump_held, state.airborne = true, false
                return "running"
            end
            state.phase, state.phase_at = "runup", now
            state.runup_x, state.runup_time = character.x, now
            return "running"
        end
        if now - state.phase_at >= SETTLE_TIMEOUT then return fail(state, player, "settle_timeout") end
        return "running"
    end
    if state.phase == "runup" then
        local contract = state.contract
        if character.on_ground ~= true then return fail(state, player, "runup_aborted") end
        local platform = platform_at(state.graph, character)
        if platform ~= edge.from then return fail(state, player, "source_mismatch") end
        local relative = (character.x - contract.launch_x) * state.sign
        if relative >= -LAUNCH_WINDOW and relative <= LAUNCH_WINDOW then
            if not player.jump() then return fail(state, player, "jump_rejected") end
            state.phase, state.phase_at = "flight", now
            state.jump_held, state.airborne = true, false
            return "running"
        elseif relative > LAUNCH_WINDOW then
            return fail(state, player, "launch_overshoot")
        end
        local direction = contract.direction or (state.sign > 0 and "right" or "left")
        if not player.move(direction) then return fail(state, player, "move_rejected") end
        local speed = contract.model_speed or 100
        if now - state.phase_at > 2 + 2 * math.abs(contract.launch_x - character.x) / speed then
            return fail(state, player, "runup_timeout")
        end
        return "running"
    end
    if state.phase == "flight" then
        if character.on_ground == false then state.airborne = true end
        if state.airborne and character.on_ground == true then
            local platform = platform_at(state.graph, character)
            if platform ~= edge.to then return fail(state, player, "landing_mismatch") end
            return done(state, player)
        end
        if character.on_ground == true and not state.airborne and now - state.phase_at >= 0.5 then
            return fail(state, player, "launch_rejected")
        end
        if state.jump_held and now - state.phase_at >= 0.3 then
            player.jump(false)
            state.jump_held = nil
        end
        if state.airborne then
            local dx = edge.destination - character.x
            if math.abs(dx) <= 4 then
                release(player)
            elseif not player.move(dx > 0 and "right" or "left") then
                return fail(state, player, "move_rejected")
            end
        end
        if now - state.phase_at > FLIGHT_TIMEOUT then return fail(state, player, "timeout") end
        return "running"
    end
    return fail(state, player, "invalid_phase")
end

local function step_drop(state, now, character, player, _velocity)
    local edge = state.edge
    if state.phase == "align" then
        if character.on_ground ~= true then
            state.airborne = true
            state.phase, state.phase_at = "wait", now
            release(player)
            return "running"
        end
        local platform = platform_at(state.graph, character)
        if platform ~= edge.from then return fail(state, player, "source_mismatch") end
        local dx = edge.destination - character.x
        if math.abs(dx) <= 8 then
            release(player)
            state.phase, state.phase_at = "launch", now
            return "running"
        end
        if not player.move(dx > 0 and "right" or "left") then return fail(state, player, "move_rejected") end
        if now - state.started_at > 10 then return fail(state, player, "timeout") end
        return "running"
    end
    if state.phase == "launch" then
        if character.on_ground == false then
            state.airborne = true
            state.phase, state.phase_at = "wait", now
            release(player)
            return "running"
        end
        local dx = edge.destination - character.x
        if math.abs(dx) > 2 and not player.move(dx > 0 and "right" or "left") then
            return fail(state, player, "move_rejected")
        end
        if now - state.phase_at > DROP_TIMEOUT then return fail(state, player, "timeout") end
        return "running"
    end
    if state.phase == "wait" then
        release(player)
        if character.on_ground == false then
            state.airborne = true
            return "running"
        end
        if state.airborne and character.on_ground == true then
            local platform = platform_at(state.graph, character)
            if platform ~= edge.to then return fail(state, player, "landing_mismatch") end
            if math.abs(character.x - edge.destination) > 20 then return fail(state, player, "landing_mismatch") end
            return done(state, player)
        end
        if now - state.phase_at > DROP_TIMEOUT then return fail(state, player, "timeout") end
        return "running"
    end
    return fail(state, player, "invalid_phase")
end

local function step_downjump(state, now, character, player, velocity)
    local edge = state.edge
    if state.phase == "align" then
        if character.on_ground ~= true then
            release(player)
            if now - state.started_at > 3 then return fail(state, player, "downjump_unavailable") end
            return "running"
        end
        local platform = platform_at(state.graph, character)
        if platform ~= edge.from then return fail(state, player, "source_mismatch") end
        if math.abs(character.x - edge.x) > ALIGN_TOLERANCE then
            if not player.move(character.x < edge.x and "right" or "left") then
                return fail(state, player, "move_rejected")
            end
            if now - state.started_at > 8 then return fail(state, player, "timeout") end
            return "running"
        end
        release(player)
        if velocity == nil or (finite(velocity) and math.abs(velocity) < 1) then
            state.phase, state.phase_at = "prehold", now
        elseif now - state.started_at > 8 then
            return fail(state, player, "timeout")
        end
        return "running"
    end
    if state.phase == "prehold" then
        if not player.move("down") then return fail(state, player, "move_rejected") end
        state.phase, state.phase_at = "launch", now
        return "running"
    end
    if state.phase == "launch" then
        if not (player.move("down") and player.jump()) then return fail(state, player, "jump_rejected") end
        state.phase, state.phase_at = "flight", now
        state.jump_held, state.airborne = true, false
        return "running"
    end
    if state.phase == "flight" then
        if character.on_ground == false then state.airborne = true end
        if state.jump_held and now - state.phase_at >= 0.3 then
            player.jump(false)
            state.jump_held = nil
            player.move(nil, "y")
        end
        if state.airborne and character.on_ground == true then
            local platform = platform_at(state.graph, character)
            if platform ~= edge.to then return fail(state, player, "landing_mismatch") end
            return done(state, player)
        end
        if character.on_ground == true and not state.airborne
            and now - state.phase_at >= SETTLE_TIMEOUT then
            return fail(state, player, "downjump_unavailable")
        end
        if now - state.phase_at > FLIGHT_TIMEOUT then return fail(state, player, "timeout") end
        return "running"
    end
    return fail(state, player, "invalid_phase")
end

function M.step(state, now, character, player, velocity)
    if type(state) ~= "table" or state.phase == "failed" then return "failed", state and state.reason end
    if state.phase == "done" then return "done" end
    if type(character) ~= "table" or not finite(character.x) or not finite(character.y) then
        return fail(state, player, "character_unavailable")
    end
    sample(state, now, character, velocity)
    local kind = state.edge.kind
    if JUMP_KINDS[kind] then return step_jump(state, now, character, player, velocity) end
    if kind == "drop" then return step_drop(state, now, character, player, velocity) end
    if kind == "downjump" then return step_downjump(state, now, character, player, velocity) end
    return fail(state, player, "unsupported_edge")
end

function M.samples(state)
    local samples = {}
    for index, item in ipairs(state.samples or {}) do samples[index] = item end
    return samples
end

return M
