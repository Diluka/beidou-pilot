-- movement 的 M2/M3/M4 边执行：跳/落/下跳、绳与传送门户。
--
-- 只负责把一条边执行完并报告 done/failed；目标规划、失败重试/临时不可达、
-- 中断恢复由 lib.agent 层的 movement 执行体负责。输入只使用 move 槽。
local terrain = require("lib.terrain")
local jump = require("lib.movement.jump")
local walk = require("lib.movement.walk")
local movement_graph = require("lib.movement.graph")
local crossing = require("lib.movement.crossing")

local M = {}

local ALIGN_TOLERANCE = 6
local SETTLE_MIN = 0.12
local SETTLE_TIMEOUT = 0.8
local LAUNCH_WINDOW = 10
local FLIGHT_TIMEOUT = 6
local DROP_TIMEOUT = 8
local SAMPLE_LIMIT = 16

local JUMP_KINDS = {jumpup = true, horizontal_jump = true}
local ROPE_KINDS = {rope_grab = true, rope_climb = true, rope_leave = true}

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

-- 走到目标 x 的共用对齐：越过目标后停止，不再满速反向，避免轻功速度下
-- 在平台上左右来回走。
local function align_towards(state, character, player, target, tolerance, now)
    local delta = target - character.x
    if math.abs(delta) <= tolerance then return "reached" end
    local direction = delta > 0 and "right" or "left"
    if state.align_direction ~= nil and state.align_direction ~= direction then
        return "crossed"
    end
    state.align_direction = direction
    if not walk.step(state, character, player, now, direction) then return "rejected" end
    state.walk_to = target
    return "moving"
end

local function platform_height(platform, x)
    if type(platform) ~= "table" or type(platform.segments) ~= "table" then return nil end
    local segments = platform.segments
    for index = 1, #segments, 4 do
        local left, right, y1, y2 = segments[index], segments[index + 1], segments[index + 2], segments[index + 3]
        if finite(left) and finite(right) and x >= left and x <= right then
            if left == right then return y1 end
            return y1 + (y2 - y1) * (x - left) / (right - left)
        end
    end
    return nil
end

local function downjump_column_clear(graph, edge, x)
    local source = graph and graph.platforms and graph.platforms[edge.from]
    local target = graph and graph.platforms and graph.platforms[edge.to]
    local source_y = source and platform_height(source, x) or nil
    local target_y = target and platform_height(target, x) or nil
    if not source_y or not target_y or target_y <= source_y then return false end
    for index, platform in ipairs(graph.platforms) do
        if index ~= edge.from and index ~= edge.to then
            local y = platform_height(platform, x)
            if y and y > source_y and y < target_y then return false end
        end
    end
    -- 下跳列上有绳时会被绳子接住，不能当作可控下跳。
    for _, rope in ipairs(graph.ropes or {}) do
        if math.abs(rope.x - x) <= 8 then
            local top, bottom = math.min(rope.y1, rope.y2), math.max(rope.y1, rope.y2)
            if bottom > source_y and top < target_y then return false end
        end
    end
    return true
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

local function setup_jump(state, miss)
    state.miss = miss
    local edge = state.edge
    local contract = edge.directional_launch
    if type(contract) == "table" and contract.unavailable == nil
        and finite(contract.start_x) and finite(contract.launch_x) then
        state.mode = "runup"
        state.contract = contract
        state.sign = finite(contract.sign) and contract.sign
            or (edge.destination > edge.x and 1 or -1)
        state.runup_start = runup_start(state)
        state.trigger = -contract.window_before
        if contract.closed_step then
            state.mode = "stair"
        elseif not contract.carry and not contract.wall_x and edge.rise > 0 and state.motion and state.motion.jump
            and state.motion.speed and state.motion.jump >= edge.rise then
            -- 静止方向跳以 0.8 倍地面速度离地。只在这一跳能落进目标台内侧时省去助跑。
            local time = math.sqrt(state.motion.jump / 1000) + math.sqrt((state.motion.jump - edge.rise) / 1000)
            local travel = contract.min_speed * (time - 0.03)
            local distance = (edge.destination - contract.launch_x) * state.sign
            local back = contract.launch_x - state.sign * contract.window_before
            local front = contract.launch_x + state.sign * contract.window_after
            local target = state.graph.platforms[edge.to]
            if distance + 4 <= travel and travel <= distance + target.right - target.left - 16
                and terrain.flat_strip(state.graph.platforms[edge.from], back, front)
                and terrain.flat_strip(target, target.left, target.right) then
                state.mode = "short"
            end
        end
        if miss and state.mode == "runup" and not contract.carry then
            -- 只在许可窗内修正。跳短时晚起，过远时早起；未证实离地不拿横移估计弹道。
            local prior = (miss.x - contract.launch_x) * state.sign
            local ideal = miss.travel and (edge.destination - miss.travel - contract.launch_x) * state.sign
            local step = contract.model_speed * 0.03
            if not ideal or math.abs(ideal - prior) < 1 then ideal = prior < 0 and 0 or -contract.window_before end
            state.trigger = math.max(-contract.window_before, math.min(contract.window_after, ideal, prior + step))
        end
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
        portal_ready_at = options.portal_ready_at,
        status = "running",
        rope = {
            active = options.rope_active == true,
            index = options.rope_index,
            node = options.rope_node,
        },
        motion = options.motion,
    }
    if edge.kind == "drop" or edge.kind == "walkoff" or edge.kind == "downjump" or edge.kind == "rope_grab"
        or edge.kind == "portal" then
        state.phase = "align"
        if edge.kind == "rope_grab" then
            local speed = state.motion and state.motion.speed
            local walk = speed and speed > 0 and math.abs(character.x - edge.x) / speed or 0
            state.approach_timeout = 10 + walk
        end
    elseif JUMP_KINDS[edge.kind] then
        setup_jump(state, options.miss)
    elseif ROPE_KINDS[edge.kind] then
        if edge.kind ~= "rope_grab" and not state.rope.active then
            state.phase = "failed"
            state.reason = "rope_mismatch"
        end
    else
        state.phase = "failed"
        state.reason = "unsupported_edge"
    end
    return state
end

local function step_jump(state, now, character, player)
    local edge, mode, contract = state.edge, state.mode, state.contract
    local u, event, landed = jump.observe(state, character, player, now)
    if event == "move_rejected" then return fail(state, player, event) end
    if state.phase == "flight" then
        if landed then
            local platform = platform_at(state.graph, character)
            if platform == edge.to then return done(state, player) end
            if platform == edge.from then state.miss = landed end
            return fail(state, player, event == "no_air" and "launch_rejected" or "landing_mismatch")
        end
        if now - state.phase_at > FLIGHT_TIMEOUT then return fail(state, player, "timeout") end
        return "running"
    end
    if now - state.started_at > 8 then return fail(state, player, "timeout") end
    if not u then
        if now - state.phase_at > 3 then return fail(state, player, "runup_unavailable") end
        return "running"
    end
    if platform_at(state.graph, character) ~= edge.from then return fail(state, player, "source_mismatch") end
    local _, reason
    if mode == "stair" then
        _, reason = jump.stair(state, u, player, now, contract.wall_x, state.sign, contract.lead, state.miss)
    elseif mode == "vertical" or mode == "short" then
        local start, radius = edge.x, 8
        if mode == "short" then
            -- 整个停步区都在合同的 [-before, +after] 范围内。
            radius = (contract.window_before + contract.window_after) / 2
            start = contract.launch_x + state.sign * (radius - contract.window_before)
        end
        local target, margin = jump.origin(start, edge.destination, radius, state.miss)
        local aligned, why = jump.align(player, u, target, margin)
        if why then return fail(state, player, why) end
        if not aligned then
            state.walk_to = target
            return "running"
        end
        state.phase = "settle"
        _, reason = jump.launch(state, u, player, now, state.sign or 0, edge.destination, mode)
    elseif state.phase == "align" then
        local aligned, why = jump.align(player, u, state.runup_start, 8)
        if why then return fail(state, player, why) end
        if not aligned then
            state.walk_to = state.runup_start
        else
            state.phase, state.phase_at = "settle", now
        end
    elseif state.phase == "settle" then
        release(player)
        if character.action_idle and math.abs(u.vx) < 1 and now - state.phase_at >= SETTLE_MIN then
            state.phase, state.phase_at = "runup", now
        elseif now - state.phase_at >= SETTLE_TIMEOUT then
            return fail(state, player, "settle_timeout")
        end
    elseif state.phase == "runup" then
        local relative = (u.x - contract.launch_x) * state.sign
        if relative > contract.window_after then return fail(state, player, "launch_overshoot") end
        -- 斜坡上的世界水平速度只是切速的投影。仅深落合同要求核实整个平地速度区间。
        if relative >= state.trigger and u.ready and u.vx * state.sign > 0 then
            if contract.carry and (u.vx * state.sign < contract.min_speed or u.vx * state.sign > contract.model_speed) then
                return fail(state, player, "runup_unavailable")
            end
            _, reason = jump.launch(state, u, player, now, state.sign, edge.destination,
                contract.carry and "carry" or "runup", contract.target.y)
        elseif relative >= math.max(0, state.trigger) then
            return fail(state, player, "runup_aborted")
        elseif not player.move(contract.direction) then
            return fail(state, player, "move_rejected")
        elseif now - state.phase_at > 2 + 2 * math.abs(relative) / contract.model_speed then
            return fail(state, player, "runup_timeout")
        end
    else
        return fail(state, player, "invalid_phase")
    end
    if reason then return fail(state, player, reason) end
    if state.flight then state.phase, state.phase_at = "flight", now end
    return "running"
end

local function step_drop(state, now, character, player, _velocity)
    local edge = state.edge
    -- 没有固定落点的开放台沿：落地就让规划者按实际支撑重定位。
    if edge.kind == "walkoff" then
        if character.on_ground ~= true then
            state.airborne = true
            release(player)
        elseif state.airborne or platform_at(state.graph, character, 5) ~= edge.from then
            return done(state, player)
        elseif not walk.step(state, character, player, now, edge.side > 0 and "right" or "left") then
            return fail(state, player, "move_rejected")
        end
        return "running"
    end
    if state.phase == "align" then
        if character.on_ground ~= true then
            state.airborne = true
            state.phase, state.phase_at = "wait", now
            release(player)
            return "running"
        end
        local platform = platform_at(state.graph, character)
        if platform ~= edge.from then return fail(state, player, "source_mismatch") end
        local alignment = align_towards(state, character, player, edge.destination, 8, now)
        if alignment == "rejected" then return fail(state, player, "move_rejected") end
        if alignment ~= "moving" then
            state.align_direction = nil
            release(player)
            state.phase, state.phase_at = "launch", now
            return "running"
        end
        if now - state.started_at > 10 then return fail(state, player, "timeout") end
        return "running"
    end
    if state.phase == "dismount" then
        if character.on_ground == true then
            state.rope.active = false
            release(player)
            return done(state, player)
        end
        if now - state.dismount_at < 0.5 then
            player.move("up")
            return "running"
        end
        player.move(nil, "y")
        state.phase, state.dismount_at = "align", nil
        state.dismount_skipped = true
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
        if math.abs(dx) > 2 and not walk.step(state, character, player, now, dx > 0 and "right" or "left") then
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
            if now - state.phase_at > 3 then return fail(state, player, "downjump_unavailable") end
            return "running"
        end
        local platform = platform_at(state.graph, character)
        if platform ~= edge.from then return fail(state, player, "source_mismatch") end
        -- 下跳只需要人在源平台上，不要求先走到某个 x；目标平台在当前 x
        -- 有落点时直接按“下 + 跳”。先横走会让轻功/重规划在平台上左右折返。
        local target_platform = state.graph.platforms[edge.to]
        local target_y = target_platform and platform_height(target_platform, character.x) or nil
        local clear = finite(target_y) and downjump_column_clear(state.graph, edge, character.x)
        if not clear then
            local alignment = align_towards(state, character, player, edge.x, ALIGN_TOLERANCE, now)
            if alignment == "rejected" then return fail(state, player, "move_rejected") end
            if alignment == "moving" then
                if now - state.started_at > 8 then return fail(state, player, "timeout") end
                return "running"
            end
            clear = downjump_column_clear(state.graph, edge, character.x)
        end
        if not clear then return fail(state, player, "downjump_blocked") end
        state.align_direction = nil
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
    if state.phase == "dismount" then
        if character.on_ground == true then
            state.rope.active = false
            release(player)
            return done(state, player)
        end
        if now - state.dismount_at < 0.5 then
            player.move("up")
            return "running"
        end
        player.move(nil, "y")
        state.phase, state.dismount_at = "align", nil
        state.dismount_skipped = true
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


local function rope_of(state)
    local ropes = state.graph and state.graph.ropes
    local index = state.edge.rope_index
    if type(ropes) ~= "table" or type(index) ~= "number" then return nil end
    for _, rope in ipairs(ropes) do
        if rope.index == index then return rope end
    end
end

local function rope_attached(state, character)
    local rope = rope_of(state)
    if type(rope) ~= "table" then return false end
    return character.on_rope == true and math.abs(character.x - rope.x) <= 10
        and character.y >= math.min(rope.y1, rope.y2) - 10
        and character.y <= math.max(rope.y1, rope.y2) + 10
end


local function passed_target(edge, character, target_y)
    if not finite(target_y) or not finite(edge.rise) then return false end
    if edge.rise < 0 then return character.y <= target_y + 6 end
    if edge.rise > 0 then return character.y >= target_y - 6 end
    return false
end

local function grab_complete(state, character, now)
    if state.edge.continuous then return end
    local grab_y = state.edge.grab_y
    if finite(grab_y) and math.abs(character.y - grab_y) > 6 then
        if passed_target(state.edge, character, grab_y) then return nil end
        state.phase, state.phase_at = "settle_grab", now
        state.grab_y = grab_y
        return "running"
    end
    return nil
end

-- 侧跳的助跑窗有时就在入口内。保留水平速度和跳键，离开门区后再按上抓绳。
function M.can_grab_up(graph, character)
    for _, portal in ipairs(graph.portals or {}) do
        if portal.type ~= 0 and portal.x and portal.y and crossing.in_range(character, portal) then return false end
    end
    return true
end

local function grab_up(state, character, player)
    if state.edge.directional_launch and not M.can_grab_up(state.graph, character) then
        return player.move(nil, "y")
    end
    return player.move("up")
end

local function step_rope_grab(state, now, character, player, velocity)
    local edge = state.edge
    local rope = rope_of(state)
    if not rope then return fail(state, player, "invalid_edge") end
    local bottom = math.max(rope.y1, rope.y2)
    local target_x = rope.x
    if state.phase == "align" then
        if character.on_rope == true then
            if math.abs(character.x - rope.x) <= 10 then
                state.rope.active, state.rope.index = true, edge.rope_index
                local pending = grab_complete(state, character, now)
                if pending then return pending end
                return done(state, player)
            end
            return fail(state, player, "rope_mismatch")
        end
        if character.on_ground ~= true then
            release(player)
            if now - state.phase_at > 3 then return fail(state, player, "rope_source_mismatch") end
            return "running"
        end
        local platform = platform_at(state.graph, character)
        if platform ~= edge.from then return fail(state, player, "rope_source_mismatch") end
        if now - state.started_at > state.approach_timeout then return fail(state, player, "rope_source_mismatch") end
        -- 侧绳轴在平台之外，不能走到绳下再起跳。按规划的支撑走廊助跑，错过窗口不能补跳。
        local launch = edge.directional_launch
        if launch then
            if launch.unavailable then return fail(state, player, "runup_unavailable") end
            local sign = launch.sign
            local remaining = (launch.launch_x - character.x) * sign
            local fast = velocity and velocity * sign >= launch.min_speed
            if not state.approaching and not fast and remaining < 30 then
                local back = math.min(30, launch.runup_distance)
                if remaining < back - 2 then
                    if not player.move(sign > 0 and "left" or "right") then return fail(state, player, "move_rejected") end
                    return "running"
                end
            end
            if remaining < -launch.window_after then return fail(state, player, "launch_overshoot") end
            state.approaching = true
            if not player.move(launch.direction) then return fail(state, player, "move_rejected") end
            state.walk_to = launch.launch_x
            if remaining > launch.window_before then return "running" end
            if not fast then return fail(state, player, "runup_unavailable") end
            if not grab_up(state, character, player) or not player.jump() then
                return fail(state, player, "jump_rejected")
            end
            state.phase, state.phase_at, state.jump_held = "grab_flight", now, true
            return "running"
        end
        local drop = edge.grab_y and edge.grab_y > character.y + 10
        -- 绳轴贴台沿或需从绳顶下行时先精确制动；沿绳按下不要求地图允许下穿。
        if edge.align or (edge.continuous and drop) then
            local u, why = jump.observe(state, character, player, now)
            if why then return fail(state, player, why) end
            if not u then return "running" end
            local aligned, reason = walk.approach(player, u, edge.align or target_x, 3, true)
            if reason then return fail(state, player, reason) end
            if not aligned or not u.ready then return "running" end
            if drop then
                if not player.move("down") then return fail(state, player, "move_rejected") end
                return "running"
            end
        end
        local dx = target_x - character.x
        -- 用当前横速和跳高估算到顶点的位移。顺路经过绳轴时直接跳，不另找助跑点。
        local motion = state.motion
        local running = not drop and not state.vertical_fallback and character.y > bottom and math.abs(dx) > 10
            and velocity and velocity * dx > 0 and motion and motion.speed and motion.jump
            and math.abs(math.abs(dx) - motion.speed * math.sqrt(2 * motion.jump / 2000)) <= LAUNCH_WINDOW
        if running then
            if not player.move(dx > 0 and "right" or "left") then return fail(state, player, "move_rejected") end
        else
            local alignment = align_towards(state, character, player, target_x, 10, now)
            if alignment == "rejected" then return fail(state, player, "move_rejected") end
            if alignment == "moving" then return "running" end
            release(player)
            state.align_direction = nil
            if velocity and math.abs(velocity) >= 1 then return "running" end
            if drop then
                state.phase, state.phase_at = "prehold", now
                return "running"
            end
            if bottom >= character.y then
                state.phase, state.phase_at = "attach_up", now
                return "running"
            end
        end
        if not player.move("up") then return fail(state, player, "move_rejected") end
        if not player.jump() then return fail(state, player, "jump_rejected") end
        state.phase, state.phase_at = "grab_flight", now
        state.jump_held, state.airborne, state.running_grab = true, false, running
        return "running"
    end
    if state.phase == "prehold" then
        if not player.move("down") then return fail(state, player, "move_rejected") end
        state.phase, state.phase_at = "launch", now
        return "running"
    end
    if state.phase == "dismount" then
        if character.on_ground == true then
            state.rope.active = false
            release(player)
            return done(state, player)
        end
        if now - state.dismount_at < 0.5 then
            player.move("up")
            return "running"
        end
        player.move(nil, "y")
        state.phase, state.dismount_at = "align", nil
        state.dismount_skipped = true
        return "running"
    end
    if state.phase == "launch" then
        if not (player.move("down") and player.jump()) then return fail(state, player, "jump_rejected") end
        state.phase, state.phase_at = "grab_flight", now
        state.jump_held, state.airborne = true, false
        return "running"
    end
    if state.phase == "attach_up" then
        if not player.move("up") then return fail(state, player, "move_rejected") end
        if rope_attached(state, character) then
            state.rope.active, state.rope.index = true, edge.rope_index
            local pending = grab_complete(state, character, now)
            if pending then return pending end
            return done(state, player)
        end
        if now - state.phase_at >= 0.8 then
            if not player.jump() then return fail(state, player, "jump_rejected") end
            state.phase, state.phase_at = "grab_flight", now
            state.jump_held, state.airborne = true, false
        end
        return "running"
    end
    if state.phase == "grab_flight" then
        if character.on_ground == false then state.airborne = true end
        if rope_attached(state, character) then
            state.rope.active, state.rope.index = true, edge.rope_index
            local pending = grab_complete(state, character, now)
            if pending then return pending end
            return done(state, player)
        end
        if state.airborne and character.on_ground == true then
            if state.running_grab then
                -- 侧向惯性抓绳落空后，退回绳正下方停稳，再按上+跳。
                release(player)
                release_jump(player, state)
                state.vertical_fallback = true
                state.running_grab = nil
                state.align_direction = nil
                state.phase, state.phase_at = "align", now
                return "running"
            end
            local rope = rope_of(state)
            local detail = string.format("rope_grab_failed:landed:x=%.0f:y=%.0f:rx=%.0f:ry=%.0f-%.0f",
                character.x or 0, character.y or 0, rope and rope.x or 0,
                rope and math.min(rope.y1, rope.y2) or 0, rope and math.max(rope.y1, rope.y2) or 0)
            return fail(state, player, detail)
        end
        -- 空中左右修正会改变抛物线，是抓绳时允许的主动操作；这里按绳轴
        -- 持续修正，不强制单向通过。
        local dx = target_x - character.x
        if math.abs(dx) > 8 then
            if not player.move(dx > 0 and "right" or "left") then
                return fail(state, player, "move_rejected")
            end
        end
        if not grab_up(state, character, player) then return fail(state, player, "move_rejected") end
        if state.jump_held then
            local hold = 0.3
            if state.motion and state.motion.jump then
                hold = 0.3 * math.max(1, state.motion.jump / 77)
            end
            if now - state.phase_at >= hold then
                player.jump(false)
                state.jump_held = nil
            end
        end
        if now - state.phase_at > 3 then return fail(state, player, "rope_grab_failed:timeout") end
        return "running"
    end
    if state.phase == "settle_grab" then
        if character.on_rope ~= true then return fail(state, player, "rope_grab_failed") end
        if math.abs(character.y - state.grab_y) <= 6 or passed_target(edge, character, state.grab_y) then
            state.rope.node = edge.to
            return done(state, player)
        end
        if not player.move(state.grab_y > character.y and "down" or "up") then
            return fail(state, player, "move_rejected")
        end
        if now - state.phase_at > 3 then return fail(state, player, "rope_grab_failed:timeout") end
        return "running"
    end
    return fail(state, player, "invalid_phase")
end

local function step_rope_climb(state, now, character, player, _velocity)
    local edge = state.edge
    local rope = rope_of(state)
    if not rope or not state.rope.active then return fail(state, player, "rope_mismatch") end
    if rope_attached(state, character) ~= true and character.on_rope ~= true then
        return fail(state, player, "rope_mismatch")
    end
    if math.abs(character.x - rope.x) > 10 then return fail(state, player, "rope_mismatch") end
    local target_y = edge.target_y
    if not finite(target_y) then return fail(state, player, "invalid_edge") end
    if math.abs(character.y - target_y) <= 6 or passed_target(edge, character, target_y) then
        state.rope.node = edge.to
        return done(state, player)
    end
    if character.on_ground == true then
        state.rope.node = edge.to
        return done(state, player)
    end
    local direction = target_y < character.y and "up" or "down"
    if not player.move(direction) then return fail(state, player, "move_rejected") end
    if now - state.started_at > (edge.timeout or 8 + math.abs(target_y - character.y) / 30) then
        return fail(state, player, "timeout")
    end
    return "running"
end

local function step_rope_leave(state, now, character, player, _velocity)
    local edge = state.edge
    local rope = rope_of(state)
    if not rope then return fail(state, player, "invalid_edge") end
    if edge.axis_exit then
        if character.on_ground and not character.on_rope then
            state.rope.active = false
            return done(state, player)
        end
        if not character.on_rope then
            release(player)
        elseif math.abs(character.x - rope.x) > 10 then
            return fail(state, player, "rope_mismatch")
        elseif not player.move(edge.axis_exit) then
            return fail(state, player, "move_rejected")
        end
        return "running"
    end
    if state.phase ~= "flight" then
        if not state.rope.active then return fail(state, player, "rope_mismatch") end
        if math.abs(character.x - rope.x) > 10 then return fail(state, player, "rope_mismatch") end
    end
    if state.phase == "align" then
        if character.on_ground == true then
            state.rope.active = false
            return done(state, player)
        end
        if not edge.side_exit and state.dismount_at == nil and state.dismount_skipped ~= true then
            local target_platform = state.graph and state.graph.platforms[edge.to]
            local probe_x = state.graph and target_platform and
                math.max(target_platform.left, math.min(target_platform.right, rope.x)) or nil
            local target_y = probe_x and platform_height(target_platform, probe_x) or nil
            if target_y and target_y <= character.y + 8 and target_y >= character.y - 48 then
                state.dismount_at, state.phase = now, "dismount"
                player.move("up")
                return "running"
            end
            state.dismount_skipped = true
        end
        state.leave_x = edge.destination
        if not finite(state.leave_x) then state.leave_x = character.x end
        state.leave_direction = state.leave_x >= character.x and "right" or "left"
        if math.abs(state.leave_x - character.x) <= 8 then
            state.leave_x = character.x + (state.leave_direction == "right" and 16 or -16)
            state.leave_direction = state.leave_x >= character.x and "right" or "left"
        end
        player.move(nil, "y")
        state.phase, state.phase_at = "launch", now
        return "running"
    end
    if state.phase == "dismount" then
        if character.on_ground == true then
            state.rope.active = false
            release(player)
            return done(state, player)
        end
        if now - state.dismount_at < 0.5 then
            player.move("up")
            return "running"
        end
        player.move(nil, "y")
        state.phase, state.dismount_at = "align", nil
        state.dismount_skipped = true
        return "running"
    end
    if state.phase == "launch" then
        if not player.move(state.leave_direction) then return fail(state, player, "move_rejected") end
        state.phase, state.phase_at = "prehold", now
        return "running"
    end
    if state.phase == "prehold" then
        if edge.side_exit and now - state.phase_at < 0.06 then return "running" end
        if not (player.move(state.leave_direction) and player.jump()) then
            return fail(state, player, "jump_rejected")
        end
        state.phase, state.phase_at = "flight", now
        state.jump_held, state.airborne = true, false
        return "running"
    end
    if state.phase == "flight" then
        if character.on_rope == false then state.rope.active = false end
        if character.on_ground == false then state.airborne = true else state.airborne = state.airborne or false end
        if state.airborne and character.on_ground == true then
            local platform = platform_at(state.graph, character)
            if platform ~= edge.to then return fail(state, player, "landing_mismatch") end
            state.rope.active = false
            return done(state, player)
        end
        local dx = state.leave_x - character.x
        if math.abs(dx) > 4 and not player.move(dx > 0 and "right" or "left") then
            return fail(state, player, "move_rejected")
        end
        if state.jump_held and now - state.phase_at >= (edge.side_exit and 0.15 or 0.3) then
            player.jump(false)
            state.jump_held = nil
        end
        if now - state.phase_at > 3 then return fail(state, player, "timeout") end
        return "running"
    end
    return fail(state, player, "invalid_phase")
end


local function step_portal(state, now, character, player, _velocity, await_vertical, world)
    local edge = state.edge
    if type(world) ~= "table" or world.ready ~= true or world.map_id ~= edge.map_id
        or type(world.scene_generation) ~= "number" then
        return fail(state, player, "scene_changed")
    end
    if state.portal_generation == nil then
        state.portal_generation = world.scene_generation
        -- 按接近起点冻结预算；用剩余距离会在长平台快走到门前时提前超时。
        local speed = state.motion and state.motion.speed
        state.approach_timeout = finite(speed) and speed > 0
            and math.min(120, 10 + 2 * math.abs(edge.x - character.x) / speed) or 10
    end
    if world.scene_generation ~= state.portal_generation then return fail(state, player, "scene_changed") end
    if not state.pressed_at and now - state.started_at >= state.approach_timeout then
        return fail(state, player, "timeout")
    end
    local platform = character.on_ground == true
        and terrain.platform_at(state.graph, character.x, character.y, 20) or nil
    if state.phase == "align" then
        if character.on_ground ~= true or platform ~= edge.from then
            return fail(state, player, "landing_mismatch")
        end
        if math.abs(character.x - edge.x) <= 12 then
            release(player)
            state.phase, state.phase_at = "settle", now
            return "running"
        end
        if not player.move(character.x < edge.x and "right" or "left") then
            return fail(state, player, "move_rejected")
        end
        state.walk_to = edge.x
        return "running"
    end
    if state.phase == "settle" then
        release(player)
        if character.on_ground ~= true or platform ~= edge.from then
            return fail(state, player, "landing_mismatch")
        end
        if math.abs(character.x - edge.x) > 16 then
            state.phase, state.phase_at = "align", now
            return "running"
        end
        if now - state.phase_at < 0.15 or (state.portal_ready_at and now < state.portal_ready_at) then
            return "running"
        end
        if await_vertical and not await_vertical() then return "running" end
        if not movement_graph.can_enter(state.graph, edge, character) then
            return fail(state, player, "portal_entrance_ambiguous")
        end
        if not player.move("up", "protected") then return fail(state, player, "move_rejected") end
        state.phase, state.pressed_at = "press", now
        return "running"
    end
    if state.phase == "press" then
        release(player)
        state.phase = "wait"
        return "running"
    end
    if state.phase == "wait" then
        local dx, dy = character.x - edge.destination, character.y - edge.target_y
        local radius = finite(edge.landing_radius) and edge.landing_radius or 40
        if character.on_ground == true and platform == edge.to
            and dx * dx + dy * dy <= radius * radius then
            return done(state, player)
        end
        local timeout = finite(edge.timeout) and edge.timeout or 3
        if now - state.pressed_at >= timeout then
            return fail(state, player, platform and platform ~= edge.from
                and "portal_landing_mismatch" or "portal_timeout")
        end
        return "running"
    end
    return fail(state, player, "invalid_phase")
end

function M.step(state, now, character, player, velocity, await_vertical, world)
    if type(state) ~= "table" or state.phase == "failed" then return "failed", state and state.reason end
    -- 仅本拍真正发出的地面对齐可配合攻击。助跑、起跳、抓绳及按门都不继承它。
    state.walk_to = nil
    if state.phase == "done" then return "done" end
    if type(character) ~= "table" or not finite(character.x) or not finite(character.y) then
        return fail(state, player, "character_unavailable")
    end
    sample(state, now, character, velocity)
    local kind = state.edge.kind
    -- 对齐时短暂被撞离地，只计算连续离地时间，不把走到起跳点的路程算作滞空。
    if state.phase == "align" and character.on_ground then state.phase_at = now end
    if JUMP_KINDS[kind] then return step_jump(state, now, character, player) end
    if kind == "drop" or kind == "walkoff" then return step_drop(state, now, character, player, velocity) end
    if kind == "downjump" then return step_downjump(state, now, character, player, velocity) end
    if kind == "rope_grab" then return step_rope_grab(state, now, character, player, velocity) end
    if kind == "rope_climb" then return step_rope_climb(state, now, character, player, velocity) end
    if kind == "rope_leave" then return step_rope_leave(state, now, character, player, velocity) end
    if kind == "portal" then return step_portal(state, now, character, player, velocity, await_vertical, world) end
    return fail(state, player, "unsupported_edge")
end

function M.samples(state)
    local samples = {}
    for index, item in ipairs(state.samples or {}) do samples[index] = item end
    return samples
end

return M
