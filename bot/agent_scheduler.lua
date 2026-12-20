-- @tick.gear 1
-- @tick.budget_ms 250
-- @tick.overrun skip
-- 手动 script start 绝对路径时，确保能按包根 require lib.*。
local function ensure_package_path()
    local source = debug.getinfo(1, "S").source
    local root = type(source) == "string" and source:match("^@(.-)/[^/]+$") or nil
    if root and root ~= "" and not package.path:find(root .. "/?.lua;", 1, true) then
        package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path
    end
end
ensure_package_path()

--
-- 默认主控发布外部请求。只有没有请求时才读取开发服静态目标。
local protocol = require("lib.agent.protocol")
local config = require("lib.config")
local scheduler = require("lib.agent.scheduler")
local navigate_handler = require("lib.agent.navigate_handler")
local crossing = require("lib.movement.crossing")
local attack_handler = require("lib.agent.attack_handler")
local hunt_handler = require("lib.agent.hunt_handler")
local idle_refuge = require("lib.agent.idle_refuge")
local world = require("lib.world")
local dev_goal = require("lib.agent.dev_goal")
local io_module = require("lib.io")

local GOAL_PATH = "/work/bot/agent-goal.conf"
local GOAL_CHECK_INTERVAL = 0.5
local REQUEST_TOPIC = "agent.goal.request"
local CANCEL_TOPIC = "agent.goal.cancel"
local STATUS_TOPIC = "agent.goal.status"
local SHARED_TTL_MS = 3000

local function read_shared(context, topic)
    local fact = context.shared.read(topic)
    if fact and context.state.controller and fact.session_id ~= context.state.controller then return end
    local value = fact and fact.value
    return type(value) == "table" and value or nil
end

local DIRECTIVE_FIELDS = {
    "region_left", "region_top", "region_right", "region_bottom",
    "selection_epoch", "focus_object_id",
}

local function copy_directive_fields(source, target)
    for _, field in ipairs(DIRECTIVE_FIELDS) do
        if type(source[field]) == "number" then target[field] = source[field] end
    end
end

local function request_spec(request)
    if type(request) ~= "table" or type(request.request_id) ~= "string" then return nil end
    if request.kind == "hunt" or request.kind == "follow" then return request end
    if request.kind == "navigate" then
        local target = {
            kind = request.target_kind or "point",
            maintenance = request.maintenance,
            tolerance = tonumber(request.tolerance) or 12,
        }
        if type(request.x) == "number" then target.x = request.x end
        if type(request.y) == "number" then target.y = request.y end
        if type(request.platform) == "number" then target.platform = request.platform end
        if type(request.block) == "string" then target.block = request.block end
        if target.kind == "crossing" then
            target.map_id, target.target_map_id, target.portal = request.map_id, request.target_map_id, request.portal
        end
        -- 顺路清怪偏好由 Handler 扩展成并发 combat 任务。
        if request.avoid_damage == 1 then
            target.avoid_damage = true
            target.map_id = request.map_id
            copy_directive_fields(request, target)
            if type(request.skill_id) == "number" then target.combat_skill_id = request.skill_id end
            if type(request.proximity_range) == "number" then
                target.combat_proximity_range = request.proximity_range
            end
            if type(request.hp_floor) == "number" then target.combat_hp_floor = request.hp_floor end
        end
        return {
            kind = "navigate",
            request_id = request.request_id,
            target = target,
        }
    end
    if request.kind == "combat" then
        local directive = {mode = request.mode, mob_ids = request.mob_ids}
        copy_directive_fields(request, directive)
        if type(request.object_ids) == "string" then directive.object_ids = request.object_ids end
        if type(request.map_id) == "number" then directive.map_id = request.map_id end
        if type(directive.mode) ~= "string" or directive.mode == "" then return nil end
        return {
            kind = "attack",
            request_id = request.request_id,
            directive = directive,
            skill_id = type(request.skill_id) == "number" and request.skill_id or nil,
            range_policy = type(request.range_policy) == "string" and request.range_policy or nil,
            proximity_range = type(request.proximity_range) == "number" and request.proximity_range or nil,
            hp_floor = type(request.hp_floor) == "number" and request.hp_floor or nil,
            positioning = true,
        }
    end
    return nil
end

local function env_of(context)
    return {
        bot_root = config.root(context),
        now = 0,
        real_now = context.tick.time,
        character = context.game and context.game.character,
        observe = function() return world.observe(context) end,
        scene = function() return context.scene end,
        players = function() return context.game.scene end,
        movement = function() return context.game.character.movement end,
        publish = function(topic, value, ttl_ms)
            if not protocol.flat(value) then return false, "invalid_value" end
            return context.shared.publish(topic, value, ttl_ms, "role")
        end,
        read = function(topic)
            return context.shared.read(topic)
        end,
        event = function(topic, value, options)
            if not protocol.flat(value) then return false, "invalid_value" end
            local ok, seq = context.events.publish(topic, value, options or {})
            if ok then io_module.event(context, "agent/" .. topic:gsub("%.", "/"), value) end
            return ok, seq
        end,
        poll = function()
            return context.events.poll()
        end,
    }
end

local function ensure_state(context)
    local state = context.state
    if not state.agent then
        state.agent = scheduler.new({
            session_id = context.tick.script_id,
            handlers = {
                navigate = navigate_handler, follow = navigate_handler, attack = attack_handler, hunt = hunt_handler,
            },
        })
    end
    state.agent_dev = state.agent_dev or {
        file_id = nil,
        goal_id = nil,
        next_check_at = 0,
        last_error = nil,
    }
    return state.agent, state.agent_dev
end

local function submit_dev_goal(agent, dev, context, now)
    local parsed = dev_goal.read(GOAL_PATH)
    if not parsed then
        dev.last_error = nil
        return
    end
    if parsed.id == dev.file_id then return end
    if dev.goal_id then scheduler.cancel_goal(agent, dev.goal_id, now) end
    local goal_id, reason = scheduler.submit_goal(agent, parsed.spec, now)
    if not goal_id then
        dev.last_error = tostring(reason or "submit_failed")
        return
    end
    dev.file_id, dev.goal_id, dev.last_error = parsed.id, goal_id, nil
    context.events.publish("agent.dev_goal", {file_id = parsed.id, goal_id = goal_id}, {
        level = "normal",
        ttl_ms = 2000,
    })
    io_module.event(context, "agent/dev_goal", {file_id = parsed.id, goal_id = goal_id})
end

local function cancel_dev_goal(agent, dev, now)
    if not dev.goal_id then return end
    scheduler.cancel_goal(agent, dev.goal_id, now)
    dev.goal_id, dev.file_id = nil, nil
end

function main(context)
    if type(context.shared) ~= "table" or type(context.events) ~= "table" then
        context.state.agent_unavailable = "shared_or_events_unavailable"
        return "done"
    end
    -- skip 不回滚 Lua 状态。只标记原来的活动目标，维护暂停或缺主控心跳时也不能丢掉这次中断。
    if context.tick.overrun and context.state.agent then
        local goal = context.state.agent.goals[context.state.agent_goal_id]
        if goal and goal.state == "active" and goal.spec.kind == "hunt" then goal.interrupted = true end
    end
    local now = protocol.active_time(context)
    if not now then
        -- 取消只发布一次；加点期间也要记住它，不能让原目标因取消事实到期而恢复。
        context.state.paused_cancel = read_shared(context, CANCEL_TOPIC) or context.state.paused_cancel
        return true, context.state.terminal
    end
    local agent, dev = ensure_state(context)
    local state = context.state
    -- 独立启动的调度器才读取开发目标；托管会话只接受所属主控的事实。
    local request = read_shared(context, REQUEST_TOPIC)
    local workers = state.controller and read_shared(context, protocol.WORKERS_TOPIC)
    -- 主控仍在但本拍没有成功提交续订时，不再派发，不把缺样等同于停止或转交开发目标。
    -- 执行器独立核对主控意图并撤下输入。主控退出由绑定包装器负责终止所有子会话。
    if state.controller and (not request or not workers or workers.scheduler ~= context.tick.script_id) then
        return true, state.terminal
    end
    local idle_epoch, advance, ground_only
    if request and request.kind == "idle" then
        idle_epoch, request = request.epoch, nil
    end
    -- 显式维护或待命覆盖所有受管目标，即使一次性取消已过期。
    if not request or request.kind == "maintenance" then
        local current = scheduler.goal_status(agent, state.agent_goal_id)
        if current and current.state == "active" and (state.controller or current.kind == "follow" or current.kind == "hunt") then
            scheduler.cancel_goal(agent, current.id, now)
        end
    end
    local cancel = read_shared(context, CANCEL_TOPIC) or state.paused_cancel
    state.paused_cancel = nil
    if request and request.kind == "advance_refuge" then
        -- 主控仍持有转职或宠物准备进度。只撤下当前执行，不回写原请求取消。
        if state.agent_goal_id then scheduler.cancel_goal(agent, state.agent_goal_id, now) end
        state.agent_goal_id, state.agent_request_id = nil, nil
        state.terminal = nil
        cancel_dev_goal(agent, dev, now)
        local scene = context.scene
        if scene and scene.map_id == request.map_id and scene.scene_generation == request.scene_generation
            and scene.character_id == request.character_id then
            idle_epoch, advance, ground_only = request.epoch, true, request.ground_only
        end
    elseif request and type(request.request_id) == "string" and request.request_id ~= state.agent_request_id then
        state.terminal = nil
        if state.agent_goal_id then scheduler.cancel_goal(agent, state.agent_goal_id, now) end
        cancel_dev_goal(agent, dev, now)
        local spec = request_spec(request)
        state.agent_crossing = spec and spec.kind == "navigate" and spec.target.kind == "crossing"
        state.crossing_generation = state.agent_crossing and context.tick.scene_generation or nil
        if not spec then
            state.agent_request_id = request.request_id
            state.agent_goal_id = nil
            state.agent_request_error = "unsupported_goal"
        else
            spec.controller, spec.request_kind = state.controller, request.kind
            local goal_id, reason = scheduler.submit_goal(agent, spec, now)
            state.agent_request_id = request.request_id
            state.agent_goal_id = goal_id
            if goal_id then
                state.agent_request_error = nil
            else
                state.agent_request_error = tostring(reason or "submit_failed")
            end
            io_module.event(context, "agent/request", {
                request_id = request.request_id,
                goal_id = goal_id or "",
                kind = spec.kind,
                reason = state.agent_request_error or "",
            })
        end
    elseif request and request.kind == "maintenance" then
        cancel_dev_goal(agent, dev, now)
    elseif not state.controller and not request and now >= dev.next_check_at then
        dev.next_check_at = now + GOAL_CHECK_INTERVAL
        local parsed = dev_goal.read(GOAL_PATH)
        if parsed then
            if parsed.id ~= dev.file_id then submit_dev_goal(agent, dev, context, now) end
        else
            cancel_dev_goal(agent, dev, now)
        end
    end
    if cancel and type(cancel.request_id) == "string" and cancel.request_id == state.agent_request_id then
        if state.agent_goal_id then scheduler.cancel_goal(agent, state.agent_goal_id, now) end
        state.agent_cancelled_request_id = cancel.request_id
        if not state.agent_crossing or not state.agent_goal_id then
            context.shared.publish(STATUS_TOPIC, {
                request_id = state.agent_request_id,
                goal_id = state.agent_goal_id or "",
                state = "cancelled",
                reason = "cancelled",
            }, SHARED_TTL_MS, "role")
        end
    end
    local env = env_of(context)
    env.now = now
    env.controller, env.workers, env.session_status = state.controller, workers, context.tick.session_status
    -- 换图暂停所有 main，但共享心跳 TTL 仍会到期。首次恢复只重开当前单段的心跳窗口，
    -- 仍由 movement 核实落点并返回结果，未恢复的执行器照常超时。
    if state.crossing_generation and state.crossing_generation ~= context.tick.scene_generation then
        state.crossing_generation = nil
        local goal = agent.goals[state.agent_goal_id]
        local task = goal and agent.tasks[goal.tasks[1]]
        if task and task.state == "active" then task.last_seen = now end
    end
    idle_refuge.step(context, env, not dev.goal_id and idle_epoch or nil, advance, ground_only)
    local ok, reason = scheduler.step(agent, env)
    if not ok then
        context.state.agent_error = tostring(reason)
        context.events.publish("agent.error", {scope = "scheduler", reason = tostring(reason)}, {
            level = "urgent",
            ttl_ms = 2000,
        })
        return "done"
    end
    if state.agent_request_id and state.agent_goal_id then
        local status = scheduler.goal_status(agent, state.agent_goal_id)
        if status then
            -- 内核取消即释放逻辑槽；原生移动键可能仍在释放，主控此时不能开始下一段。
            local releasing = state.agent_crossing and status.state == "cancelled"
                and not crossing.released(context.game.player)
            if status.state == "cancelled" and not releasing then state.agent_crossing = nil end
            local report = {
                request_id = state.agent_request_id,
                goal_id = status.id,
                state = releasing and "cancelling" or status.state,
                reason = tostring(status.reason or ""),
            }
            context.shared.publish(STATUS_TOPIC, report, SHARED_TTL_MS, "role")
            -- 主控先于调度器运行。过门仍在等待放键时不缓存取消终态。
            if report.state == "failed" or report.state == "cancelled" or report.state == "done" then
                state.terminal = report
            elseif status.kind == "hunt" then
                local goal = agent.goals[status.id]
                local order = goal.runtime and goal.runtime.order
                if order then
                    -- 只告诉显示端已经处理过哪一版，不给过期指令、目标或坐标续命。
                    report.hunt_version = order.version
                    report.reported_at = context.tick.time
                    return true, report
                end
            end
        end
    end
    return true, state.terminal
end
