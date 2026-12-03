-- beidou-bot-input-contract: slots-v1
-- bot 主循环单次回调预算：GUI 宿主调度抖动和换图/规划/落盘叠加时实测可到 ~600ms。
-- 放宽到 1000ms 并改用 skip：偶发超限只中断当次调用，不终止长跑会话；异常持续卡死仍由宿主监控。
-- @tick.budget_ms 1000
-- @tick.overrun skip
local io_module = require("lib.io")
local plugin_host = require("lib.plugin_host")
local arbiter = require("lib.arbiter")
local action_executor = require("lib.action_executor")
local intake = require("lib.intake")
local state_module = require("lib.state")
local world_module = require("lib.world")
local mob_hp = require("lib.mob_hp")
local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local follow_phase = require("lib.follow_phase")
local hunt_phase = require("lib.hunt_phase")
local follow_crossmap = require("lib.follow_crossmap")
local navigate = require("lib.target")
local combat = require("lib.combat")
local resident = require("lib.resident")
local growth_admission = require("lib.growth_admission")
local recovery = require("lib.recovery")
local equipment = require("lib.equipment")
local supply = require("lib.supply")
local return_scroll = require("lib.return_scroll")
local loot = require("lib.loot")
local hunt = require("lib.hunt")
local idle = require("lib.idle")
local travel = require("lib.travel")
local defaults = require("defaults")
local memory_module = require("lib.memory")
local metrics_module = require("lib.metrics")
local map_heat = require("lib.map_heat")
local survival_signal = require("lib.survival_signal")
local workflow_window = require("lib.workflow_window")
local controller_state = require("lib.controller_state")
local domain_channel = require("lib.domain_channel")

-- 主控事件消费者链：仲裁器是唯一 poll 入口，action.request 交给动作代理执行器
-- （T4.2c 事务槽单一写者），其他事件交给外部意图入口消费 external 裁决（T7）。
local function dispatch_consumer(context, event)
    if action_executor.consumer(context, event) then return true end
    return intake.consumer(context, event)
end

-- 主控动作状态事实（R1a）的共享事实 TTL；每 tick 重发一次做租约式续期。
local CONTROLLER_STATE_TTL_MS = 1000
-- R1f/R1b：获得应用窗口并已应用命令发布 command.<kind> 总线事件（浅层标量）。
-- status/revive 等只读或生命优先命令不在事件范围内。
local COMMAND_EVENT_KINDS = {hunt = true, follow = true, stay = true, stop = true, move = true, supply = true}

local function main(context)
    local memory = context.state
    if not memory.bot then
        memory.bot_root = memory.bot_root or "/work/bot"
        state_module.bot_root = memory.bot_root
        memory.bot = state_module.new()
        memory.bot.player = context.game.player
        memory.started_at = context.tick.time
        memory.last_poll = nil
        memory.force_publish = true
        io_module.event(context, "mode", {mode = "recover", reason = memory.bot.last_error})
        -- 主控事件 consumer 链只注册一次；arbiter 每 tick poll 时回调。
        if type(arbiter.set_consumer) == "function" then
            pcall(arbiter.set_consumer, context, dispatch_consumer)
        end
    end

    local bot = memory.bot
    -- T4.3 R3：插件主机把清单会话身份发布为 bot.sessions 事实；主控据此发现
    -- Runtime 会话，覆盖迁移期 CLI 的 extra_context 注入（显式自部署无该事实时
    -- 仍回退旧字段）。
    local session_fact = context.shared and context.shared.read("bot.sessions")
    local hosted_sessions = session_fact and session_fact.value
    if type(hosted_sessions) == "table" and hosted_sessions.managed == "1" then
        context.behavior_sessions = {idle = hosted_sessions.idle, navigate = hosted_sessions.navigate,
            follow = hosted_sessions.follow, hunt = hosted_sessions.hunt}
        context.growth_sessions = {equipment = hosted_sessions.equipment, ap = hosted_sessions.ap,
            sp = hosted_sessions.sp}
        context.survival_session_id = hosted_sessions.survival
    end
    -- T4.3 R1f-2：行为激活改由框架持久命令事实驱动。主控把“当前行为命令”
    -- 维护在这里并发布 bot.command_state；行为插件不再从 controller_state.mode
    -- 推导激活条件。mode 仍作为派生投影保留给 state/ops，删除在 R1f-2 后续切片。
    -- 兼容旧 state（单会话自部署/checkpoint/测试夹具）直接写 mode：只有外部
    -- 写入使 mode 与上一 tick 投影不同时才采纳；生产运行时 mode 由本函数投影，
    -- 两者始终一致。
    local previous_projection = bot.phase or bot.behavior_kind or "idle"
    if bot.mode ~= nil and bot.mode ~= previous_projection then
        if bot.mode == "idle" or bot.mode == "hunt" or bot.mode == "follow" then
            bot.phase, bot.behavior_kind = nil, bot.mode
        else
            bot.phase = bot.mode
        end
    end
    if bot.behavior_kind == nil then bot.behavior_kind = "idle" end
    if type(memory.behavior) ~= "table" then
        memory.behavior = {kind = bot.behavior_kind or "idle", issued_at_ms = os.time() * 1000}
    end
    if bot.phase == nil and bot.mode == "recover" then bot.phase = "recover" end
    bot.mode = nil
    local behavior = memory.behavior
    if bot.phase == nil and bot.behavior_kind and bot.behavior_kind ~= behavior.kind then
        -- 兼容旧单会话入口/测试夹具直接写 mode 的初始化。
        behavior.kind = bot.behavior_kind
    end
    -- T4.3 R2：mode 状态机删除，mode 只由业务阶段 phase 与命令行为事实派生。
    local function current_mode()
        return bot.phase or behavior.kind or "idle"
    end
    local function set_behavior(kind, target, command)
        local request_id = command and command.id or nil
        if behavior.kind == kind and behavior.target == target and behavior.request_id == request_id then
            return
        end
        behavior.kind, behavior.target = kind, target
        behavior.request_id = request_id
        behavior.source = command and command.source or (kind == "idle" and "system" or "main")
        behavior.issued_at_ms = os.time() * 1000
        memory.force_publish = true
    end
    local function transition_mode(mode, reason)
        local ok = state_module.transition(bot, mode, reason)
        behavior.kind = bot.behavior_kind or behavior.kind
        return ok
    end
    local behavior_sessions = context.behavior_sessions or {}
    local idle_session = behavior_sessions.idle
    local binding_authorized = false
    local resident_config = bot.config or defaults
    local can_delegate = context.growth_sessions ~= nil or (resident_config.resident_equipment_enabled == 0
        and resident_config.resident_ap_enabled == 0 and resident_config.resident_sp_enabled == 0)
    -- R1f-2b-2：插件主机托管运行时由清单会话负责行为执行；会话故障由插件主机
    -- 重启，主控不再直连执行 idle/hunt/follow 回退。显式单会话自部署（无清单
    -- 主机注入）保留原回退路径。
    local hosted_runtime = context.plugin_root ~= nil
    local can_delegate_idle = idle_session and can_delegate
    local scoped_supply = can_delegate_idle and context.survival_session_id and context.shared
    local now = context.tick.time
    local profile_mark = context.tick.profile_mark
    local current_phase = "entry"
    local function current_primary()
        local coordinator = context.shared.read("bot.primary_goal")
        local goal = coordinator and coordinator.session_id == "resident-primary-goal" and coordinator.value
        if goal and (goal.controller_session_id or goal.executor_session_id) == context.tick.script_id then return goal end
    end
    -- R1f：stop/stay 回执不再依赖 coordinator goal 代际；直接确认旧行为会话已
    -- 放键、仲裁器没有其它行为 holder（idle 接管是目标状态）。
    local function idle_release_confirmed()
        if context.tick and context.tick.control_release_pending == true then return false end
        local holder = arbiter.holder(context)
        if holder and type(holder.plugin) == "string" and holder.plugin:match("^behavior:")
            and holder.plugin ~= "behavior:idle" then return false end
        for _, id in pairs(behavior_sessions) do
            local worker = context.tick.session_status(id)
            if worker and worker.status == "running" and worker.control_released ~= true then return false end
        end
        return true
    end
    -- R1e-2：导航结果由 navigate 会话按请求 id 发布，主控只按 id 取结果。
    local function navigation_result(trip)
        local fact = context.shared.read("bot.navigate_result")
        local result = fact and fact.value
        if type(result) == "table" and result.request_id == trip.id
            and (result.status == "arrived" or result.status == "failed") then
            return result
        end
    end
    local function release_binding()
        if memory.binding_nav == nil then return true end
        memory.binding_nav = nil
        return true
    end
    local function mark(phase)
        current_phase = phase
        if profile_mark then profile_mark(phase) end
    end
    local function report_quick_move(reason)
        local request = memory.quick_move
        if not request then return end
        memory.quick_move = nil
        if not io_module.move_result(context, request.id, reason) then
            io_module.event(context, "error", {reason = "move_result_write_failed", id = request.id})
        end
        io_module.event(context, "move/result", {id = request.id, kind = request.kind, target = request.target,
            reason = reason or "arrived"})
    end
    local function finish_quick_move(reason)
        local previous = current_mode()
        if memory.travel then travel.stop(memory.travel, context) end
        if memory.mover then move.stop(memory.mover) end
        local released, release_reason = context.game.player.stop("owned")
        reason = reason or (not released and (release_reason or "player_stop_failed") or nil)
        memory.travel, memory.navigation = nil, nil
        transition_mode("idle", reason or "arrived")
        if context.shared then memory.primary_idle_release = true end
        bot.target, bot.path, bot.last_error = nil, nil, reason
        memory.force_publish = true
        io_module.event(context, "mode", {from = previous, mode = "idle", reason = reason or "arrived"})
        report_quick_move(reason)
    end
    local metric_call, metrics_sampled
    local heat_projected, heat_target_id
    local workflow_hold
    local function publish(current_world)
        mark("publish")
        -- T4.2c 动作代理在 tick 收尾统一执行：本会话稍早的 player.stop("owned")
        -- 会清掉刚写入的动作草稿，所以必须等全部清理逻辑结束后再提交。
        local flush_ok, flush_reason = pcall(action_executor.flush, context)
        if not flush_ok then
            io_module.event(context, "action_executor/error", {reason = tostring(flush_reason)})
        end
        local retreat = memory.supply_retreat
        if retreat and retreat.failed then bot.last_error = "supply_retreat_" .. retreat.failed end
        if memory.metrics and not metrics_sampled then
            -- An early return skipped the platform projection; do not bridge the gap.
            metric_call("observe", context, {ready = false})
            memory.metrics_visit = nil
        end
        mob_hp.observe(context, current_world)
        local character, platform = current_world.character
        local previous_visit = memory.hunt_visit
        -- One observation after each decision, including ticks that return early
        -- for resident work, retreat or a mode change. Never use a route target.
        if current_mode() == "hunt" or previous_visit or memory.hunt_visit_candidate then
            local reason
            if current_mode() == "dead" then reason = "death"
            elseif memory.supply_retreat then reason = "retreat"
            elseif current_mode() ~= "hunt" then reason = "mode_changed"
            elseif memory.travel or memory.binding_nav then reason = "travel" end
            if not reason and current_world.ready and character and character.on_ground == true
                and memory.graph and memory.graph_generation == current_world.scene_generation then
                platform = character.platform
                if not platform and character.x ~= nil and character.y ~= nil then
                    platform = terrain.platform_at(memory.graph, character.x, character.y,
                        memory.graph.model and memory.graph.model.stand_height)
                end
            end
            hunt.observe_visit(context, current_world, platform, reason)
        end
        local config = bot.config or defaults
        if config.map_heat_enabled ~= 0 and heat_projected and platform and context.game.heat_sample then
            local key = map_heat.context(context, config, memory.graph)
            if key then context.game.heat_sample(key, heat_target_id) end
        end
        -- R1e-2：导航请求事实。quick move 与地图绑定回图由 navigate 会话自主
        -- 激活执行；主控只发布请求、按 id 消费结果，不再委派 goal。请求事实与
        -- 世界观察解耦：跳图加载期间也持续续期，避免 navigate 会话因事实过期撤销。
        if context.shared then
            local navigate_trip = memory.quick_move or memory.binding_nav
            if navigate_trip then
                local navigate_request = {
                    id = navigate_trip.id,
                    kind = navigate_trip.kind,
                    target = tostring(navigate_trip.target),
                    route_path = navigate_trip.path,
                    deadline = navigate_trip.deadline,
                    map_id = navigate_trip.map_id,
                    scene_generation = navigate_trip.generation,
                    character_id = navigate_trip.character_id,
                    nav_generation = navigate_trip.nav_generation,
                }
                context.shared.publish("bot.navigate_request", navigate_request, 2000, "role")
                if memory.navigate_audit_id ~= navigate_trip.id then
                    memory.navigate_audit_id = navigate_trip.id
                    io_module.event(context, "navigate/request", navigate_request)
                end
            else
                memory.navigate_audit_id = nil
            end
        end
        if context.shared then
            local command_state = {
                kind = behavior.kind,
                issued_at_ms = behavior.issued_at_ms,
            }
            if behavior.target then command_state.target = behavior.target end
            if behavior.request_id then command_state.request_id = behavior.request_id end
            if behavior.source then command_state.source = behavior.source end
            context.shared.publish("bot.command_state", command_state, CONTROLLER_STATE_TTL_MS, "role")
            local command_signature = tostring(behavior.kind) .. "|" .. tostring(behavior.target) .. "|"
                .. tostring(behavior.request_id)
            if memory.command_state_signature ~= command_signature then
                memory.command_state_signature = command_signature
                io_module.event(context, "command/state", command_state)
            end
        end
        -- R2：主控当前控制者/窗口事实。成长 admission 等消费方改为读取它，先在
        -- 保持行为等价的前提下减少对 coordinator goal 代际的依赖。
        if context.shared then
            -- R1f-2b-2：协调者观察者直接消费本事实，不再有 bot.primary_executor 委派；
            -- 世界未就绪时不提供 executor kind，让协调者保持等待。
            local controller_context = {
                controller_session_id = context.tick.script_id,
                mode = current_mode(),
                scene_generation = current_world and current_world.scene_generation or nil,
                growth_window = memory.growth_lane and memory.growth_lane.claim
                    and memory.growth_lane.claim.window or nil,
                growth_supply_token = workflow_hold and workflow_hold.token or nil,
                growth_blocked = memory.growth_blocked and 1 or 0,
                status = memory.primary_idle_request and memory.primary_idle_request._transaction_unknown
                    and "transaction_unknown" or "ready",
            }
            local growth_workflow = memory.growth_workflow
            if type(growth_workflow) == "table" then
                if growth_workflow.token then controller_context.growth_workflow_token = growth_workflow.token end
                if growth_workflow.equipment_ref then
                    controller_context.growth_workflow_equipment_ref = growth_workflow.equipment_ref
                end
                if growth_workflow.expires_at then
                    controller_context.growth_workflow_expires_at = growth_workflow.expires_at
                end
                if growth_workflow.scene_generation then
                    controller_context.growth_workflow_scene_generation = growth_workflow.scene_generation
                end
            end
            if current_world and current_world.ready then
                local request = memory.primary_idle_request
                local quick = memory.quick_move
                local trip = quick or binding_authorized and memory.binding_nav
                local kind = workflow_hold and workflow_hold.kind or request and "idle" or quick and "navigate"
                    or (current_mode() == "retreat" or current_mode() == "supply_hold") and "supply"
                    or (trip or current_mode() == "travel") and "navigate"
                    or (current_mode() == "hunt" or current_mode() == "follow") and current_mode() or "idle"
                controller_context.kind = kind
                local target = not workflow_hold and (trip and trip.target or bot.target) or nil
                if type(target) == "string" and target ~= "" then controller_context.target = target end
                local request_id = workflow_hold and workflow_hold.token or request and request.id
                    or trip and trip.id or kind == "follow" and memory.follow_request_id or nil
                if request_id ~= nil then controller_context.request_id = tostring(request_id) end
            end
            local controller_character = current_world and current_world.character
            if controller_character and type(controller_character.id) == "number"
                and controller_character.id > 0 then
                controller_context.character_id = controller_character.id
            end
            context.shared.publish("bot.controller_context", controller_context, CONTROLLER_STATE_TTL_MS, "role")
            local controller_context_signature = tostring(controller_context.mode) .. "|"
                .. tostring(controller_context.status) .. "|" .. tostring(controller_context.growth_window)
                .. "|" .. tostring(controller_context.growth_supply_token)
                .. "|" .. tostring(controller_context.kind) .. "|" .. tostring(controller_context.request_id)
                .. "|" .. tostring(controller_context.growth_blocked)
                .. "|" .. tostring(controller_context.growth_workflow_token)
            if memory.controller_context_signature ~= controller_context_signature then
                memory.controller_context_signature = controller_context_signature
                io_module.event(context, "controller/context", controller_context)
            end
        end
        -- R1a：把主控在行为委派之外直接操作的窗口投影成共享事实，供行为插件
        -- 自主激活前判断“主控是否正在动作”。本切片只发布事实与变化审计，不改
        -- 现有动作路径；R1c 起由行为插件消费（见 docs/BOT_FRAMEWORK.md §9.4）。
        if context.shared then
            local snapshot = controller_state.snapshot(memory, current_mode(),
                current_world and current_world.scene_generation)
            context.shared.publish("bot.controller_state", snapshot, CONTROLLER_STATE_TTL_MS, "role")
            local signature = (snapshot.busy and snapshot.kind or "idle") .. "|" .. tostring(snapshot.mode)
                .. "|" .. tostring(snapshot.target)
            if memory.controller_signature ~= signature then
                memory.controller_signature = signature
                io_module.event(context, "controller/state", {
                    busy = snapshot.busy,
                    kind = snapshot.kind,
                    mode = snapshot.mode,
                    target = snapshot.target,
                    scene_generation = snapshot.scene_generation,
                })
            end
            -- controller_field 是单 tick 的接管窗口：发布后清除，下一 tick 由执行分支
            -- 重新设置（仍在接管时保持 busy）。
            memory.controller_field = nil
        end
        return io_module.publish(context, current_world, now, current_mode())
    end
    mark("metrics")
    local function metrics_error(reason)
        if not memory.metrics_error_at or now < memory.metrics_error_at or now - memory.metrics_error_at >= 20 then
            memory.metrics_error_at = now
            pcall(io_module.event, context, "metrics/error", {reason = tostring(reason)})
        end
    end
    if memory.metrics_initialized == nil then
        memory.metrics_initialized = true
        local enabled = (bot.config or defaults).metrics_enabled
        if enabled == nil then enabled = defaults.metrics_enabled end
        if enabled ~= 0 then
            local ok, result, reason = pcall(metrics_module.new, (memory.bot_root or "/work/bot") .. "/metrics.json")
            if ok and result then memory.metrics = result else metrics_error(ok and reason or result) end
        end
    end
    mark("entry")
    metric_call = function(method, ...)
        if not memory.metrics then return end
        if method == "observe" then metrics_sampled = true end
        local previous_phase = current_phase
        mark("metrics")
        local ok, result, reason = pcall(metrics_module[method], memory.metrics, ...)
        if not ok then
            metrics_error(result)
            memory.metrics = nil -- a partially mutated accumulator is not safe to reuse
        elseif result == false and (method ~= "observe" or reason == "invalid_time") then metrics_error(reason) end
        mark(previous_phase)
    end
    local persistence_config = bot.config or defaults
    local memory_reconcile_enabled = persistence_config.memory_enabled ~= nil
        and persistence_config.memory_enabled ~= 0
    local persistence_enabled = memory_reconcile_enabled or persistence_config.resident_equipment_enabled ~= 0
    if persistence_enabled and not memory.store then
        local store_root = memory.bot_root or "/work/bot"
        memory.store = memory_module.load(store_root .. "/memory.lua", now)
        memory.store_path = store_root .. "/memory.lua"
    end
    mark("world")
    local world, observe_error = world_module.observe(context)
    -- 公共插件主机：没有注入 plugin_root/context.plugins 时 no-op；内部故障只记事件，不影响主流程。
    local plugin_ok, plugin_reason = pcall(plugin_host.step, context)
    if not plugin_ok then
        io_module.event(context, "plugin_host/error", {reason = tostring(plugin_reason)})
    end
    -- T6：域协调器接口预留。外部桥写入的有界 domain.assignment 槽位文件按一般
    -- 总线事件发布（含 bot/域标识），主控不据此直接操作动作槽，本地仲裁机制不变。
    local domain_ok, domain_processed, domain_reason = pcall(domain_channel.poll, context)
    if not domain_ok then domain_reason = tostring(domain_processed) end
    if domain_ok and domain_reason == "disabled" then domain_reason = nil end
    if domain_reason then
        if memory.domain_error_reason ~= domain_reason or not memory.domain_error_at
            or now - memory.domain_error_at >= 10 then
            memory.domain_error_reason, memory.domain_error_at = domain_reason, now
            io_module.event(context, "domain/channel_error", {reason = domain_reason})
        end
    else
        memory.domain_error_reason, memory.domain_error_at = nil, nil
    end
    -- 主控仲裁决策层：每 tick 单入口 poll 事件总线；无事件/插件时 no-op。
    local arbiter_ok, arbiter_result, arbiter_reason = pcall(arbiter.step, context)
    if not arbiter_ok then
        io_module.event(context, "arbiter/error", {reason = tostring(arbiter_result)})
    elseif arbiter_result == false then
        io_module.event(context, "arbiter/error", {reason = tostring(arbiter_reason or "unknown")})
    end
    if memory_reconcile_enabled and world and world.ready and world.character then
        -- 客户端观察为唯一权威：启动/运行中以 live 覆盖 memory 冲突字段并发布修复事件
        local live = {
            mode = current_mode(), map_id = world.map_id, level = world.character.level,
            x = world.character.x, y = world.character.y, hp = world.character.hp,
            on_ground = world.character.on_ground,
        }
        local repairs = memory_module.reconcile(memory.store, "bot", live)
        if #repairs > 0 and memory.store.__synced then
            io_module.event(context, "memory/repair", {repairs = repairs, map_id = world.map_id})
        end
        memory.store.__synced = true
    end
    if not world then
        memory.combat = nil
        context.game.player.stop("owned")
        local retreat = memory.supply_retreat
        if retreat and not retreat.cancelled then
            retreat.status, retreat.protection_reason = "waiting_observation", "world_unavailable"
        end
        metric_call("observe", context, {ready = false})
        memory.metrics_visit = nil
        bot.last_error = observe_error or "world_unavailable"
        if memory.quick_move and now >= memory.quick_move.deadline then finish_quick_move("move_timeout") end
        io_module.event(context, "error", {reason = bot.last_error})
        memory.force_publish = true
        publish({character = {}})
        return
    end

    local function abort_sweep(preserve_action)
        if memory.mover and memory.mover.loot and memory.mover.loot.sweep then
            loot.step(context, world, {sweep_abort = true, preserve_action = preserve_action}, memory.mover)
        end
    end
    local function cancel_combat(preserve_action)
        if memory.combat or (memory.idle_guard and memory.idle_guard.action == "combat") then
            combat.step(context, world, nil, memory.mover, {preserve_action = preserve_action == true})
        end
    end

    local function check_supply()
        return supply.current(context, world)
    end

    local function begin_retreat(reason, request_id, source)
        cancel_combat()
        abort_sweep()
        if memory.mover then move.stop(memory.mover) end
        if memory.travel then travel.stop(memory.travel, context) end
        if memory.equipment_takeover_active then equipment.interrupt(context) end
        memory.equipment_takeover_active = nil
        context.game.player.stop("owned")
        memory.travel, memory.mover, memory.mover_attempt_generation = nil, nil, nil
        memory.idle_guard, memory.idle_rope_exit, memory.follow_rope_exit = nil, nil, nil
        memory.hunt_action, memory.hunt_drop, memory.hunt_patrol = nil, nil, nil
        memory.path_target, memory.navigation = nil, nil
        local previous, target = current_mode(), bot.target
        bot.target, bot.path = nil, nil
        transition_mode("retreat", reason)
        io_module.event(context, "mode", {from = previous, mode = "retreat", reason = reason})
        local handoff = scoped_supply and (context.tick.script_id .. string.format("-%.0f", context.tick.index)) or nil
        memory.supply_retreat = {reason = reason, request_id = request_id, source = source, status = "withdrawing",
            handoff_id = handoff, resume_kind = source == "resident_supply" and handoff and previous or nil,
            resume_target = previous == "follow" and target or nil, resume_suspended = memory.travel_suspended}
        memory.force_publish = true
        return memory.supply_retreat
    end

    local character = world.character or {}
    local retreat_observed = world.ready and type(world.map_id) == "number" and type(world.scene_generation) == "number"
        and type(character.x) == "number" and type(character.y) == "number"
        and type(character.hp) == "number" and character.hp > 0
    if character.hp ~= nil and character.hp <= 0 and current_mode() ~= "dead" then
        local previous = current_mode()
        cancel_combat()
        abort_sweep()
        bot.player.stop("owned")
        if memory.mover then move.stop(memory.mover) end
        if memory.travel then travel.stop(memory.travel, context) end
        report_quick_move("character_dead")
        if bot.supply_inflight or bot.supply_requested then
            io_module.event(context, "supply/command", {result = "error", reason = "character_dead",
                request_id = bot.supply_inflight or bot.supply_requested, session_id = context.tick.script_id})
        end
        bot.supply_inflight, bot.supply_requested = nil, nil
        bot.target, bot.path = nil, nil
        bot.resident = {module = "recovery", status = "idle", reason = "character_dead"}
        if memory.equipment_takeover_active then equipment.interrupt(context) end
        memory.equipment_takeover_active = nil
        memory.travel, memory.path_target, memory.navigation, memory.travel_failed = nil, nil, nil, nil
        memory.mover, memory.mover_attempt_generation, memory.supply_retreat = nil, nil, nil
        memory.idle_guard, memory.idle_rope_exit, memory.follow_rope_exit = nil, nil, nil
        memory.hunt_action, memory.hunt_drop, memory.hunt_patrol = nil, nil, nil
        memory.travel_suspended = true
        transition_mode("dead", "hp_zero")
        io_module.event(context, "mode", {from = previous, mode = "dead", reason = "hp_zero"})
        memory.force_publish = true
    end

    mark("poll")
    local commands = {}
    if memory.last_poll == nil or now - memory.last_poll >= 0.5 then
        memory.last_poll = now
        local polled, poll_error = io_module.poll(context, now)
        if polled then
            commands = polled
        else
            bot.last_error = poll_error or "poll_failed"
            io_module.event(context, "error", {reason = bot.last_error})
        end
    end
    -- T7 统一外部意图入口：可执行命令进入 latest-only 外部意图序列，由仲裁器
    -- external 通道强制切换；status 只读与 revive 生命优先保持旧立即路径
    -- （优先级边界见 docs/BOT_FRAMEWORK.md §3.4）。external_intake=0 或 Runtime
    -- 无事件总线时整段跳过，全部命令走旧立即路径。
    local intake_granted
    if intake.enabled(context) then
        local immediate = {}
        for _, command in ipairs(commands) do
            if intake.eligible(context, command) then
                if not intake.submit(context, command) then immediate[#immediate + 1] = command end
            else
                immediate[#immediate + 1] = command
            end
        end
        commands = immediate
        intake_granted = intake.step(context)
        if intake_granted then table.insert(commands, 1, intake_granted) end
    end
    local function finish_idle_receipt(request, ok, reason)
        if request._receipt_reported then return end
        request._receipt_reported = true
        intake.ack(context, {
            id = request.id, _path = request._path, _ok = ok, _reason = reason,
        })
    end
    local function idle_expired(request)
        return request.ttl > 0 and os.time() * 1000 - request.created_ms >= request.ttl * 1000
    end
    local idle_request = memory.primary_idle_request
    if not idle_request then
        for index, command in ipairs(commands) do
            if command._ok and command.kind == "stop" and command.source == "cli"
                and command.session_id == context.tick.script_id and tonumber(command.character_id) == character.id then
                local transaction = context.game.player.status().slots.transaction
                if transaction.input_action and transaction.dispatched and transaction.effect == "unknown"
                    and transaction.feedback_session_id == context.tick.script_id then
                    command._transaction_unknown = transaction.input_action
                    idle_request, memory.primary_idle_request = command, command
                    table.remove(commands, index)
                    break
                end
            end
        end
    end
    if idle_request and idle_request._transaction_unknown then
        -- Do not clear the native transaction lane until its old result is
        -- definitive. It has already dispatched and cannot be retried here.
        local transaction = context.game.player.status().slots.transaction
        local outcome_known = transaction.input_action == idle_request._transaction_unknown
            and transaction.feedback_session_id == context.tick.script_id
            and (transaction.effect == "confirmed" or transaction.effect == "rejected")
        if idle_request._transaction_unknown == "revive" and character.hp and character.hp > 0 then
            outcome_known = true -- native may already have cleared the revive lane
        end
        if outcome_known then
            idle_request._transaction_unknown = nil
            memory.primary_idle_request = nil
            -- 外部意图命令可能已由 intake.step 插回 commands 前端，避免同一命令重复入列。
            if idle_request ~= intake_granted then table.insert(commands, 1, idle_request) end
        else
            -- 外部意图命令不在这里收口：下一 tick intake.step 会再次返回，写回执
            -- 丢弃会同时造成回执冲突与 intent 状态悬挂；其余命令保持旧立即拒绝语义。
            for _, command in ipairs(commands) do
                if not command._skip_receipt and not command._intake_request_id then
                    finish_idle_receipt(command, false, "transaction_unknown")
                end
            end
            if idle_expired(idle_request) then finish_idle_receipt(idle_request, false, "transaction_unknown") end
            return publish(world)
        end
    end
    local pending = memory.revive_pending
    if pending then
        local command = pending.command
        local finished, reason
        if pending.cancelled then finished, reason = false, "revive_cancelled" end
        for _, incoming in ipairs(commands) do
            if incoming._ok and (incoming.kind == "stop" or incoming.kind == "stay")
                and (not incoming.session_id or incoming.session_id == tostring(context.tick.script_id))
                and (not incoming.character_id or character.id ~= nil and tonumber(incoming.character_id) == character.id) then
                finished, reason = false, "revive_cancelled"
                break
            end
        end
        if finished == nil and command.ttl and command.ttl > 0
            and os.time() * 1000 - command.created_ms >= command.ttl * 1000 then
            finished, reason = false, "expired"
        end
        if finished == nil then finished, reason = recovery.step(context, world, pending) end
        if finished ~= nil then
            bot.player.stop("owned")
            memory.revive_pending = nil
            command._ok = finished
            command._reason = not finished and reason or nil
            command._revive_finished = command.kind == "revive"
            table.insert(commands, 1, command)
            io_module.event(context, "revive", {id = command.id, reason = reason})
        end
        bot.resident = {module = "recovery", status = finished == false and "fault" or "claiming", reason = reason}
    end
    if current_mode() == "dead" and world.ready and character.hp and character.hp > 0
        and character.id and world.map_id and character.x and character.y then
        transition_mode("recover", "revived")
        io_module.event(context, "mode", {from = "dead", mode = "recover", reason = "revived"})
        memory.force_publish = true
    end

    -- R1f/R1b：命令获得应用窗口并应用成功后发布恰好一条 command.<kind> 总线事件，
    -- 同时写 command/event 审计；被拒绝、superseded/expired 的命令不发布。
    local function publish_command_event(command)
        if not COMMAND_EVENT_KINDS[command.kind] then return end
        local value = {
            kind = command.kind,
            request_id = tostring(command.id),
            source = command.source ~= nil and tostring(command.source) or "host",
            issued_at = now,
            ttl = tonumber(command.ttl) or 0,
        }
        if command.target ~= nil then value.target = tostring(command.target) end
        local api = context.events
        if type(api) ~= "table" or type(api.publish) ~= "function" then return end
        local called, seq = pcall(api.publish, "command." .. command.kind, value, {level = "normal"})
        if called and seq ~= nil then
            io_module.event(context, "command/event", value)
        end
    end

    for _, command in ipairs(commands) do
        local previous_mode, previous_target = current_mode(), bot.target
        local deferred, leave_supply_hold
        local retreat = memory.supply_retreat
        if command._ok and (command.session_id or command.character_id) then
            if command.session_id and command.session_id ~= tostring(context.tick.script_id) then
                command._ok, command._reason = false, "session_mismatch"
            elseif command.character_id and (character.id == nil or tonumber(command.character_id) ~= character.id) then
                command._ok, command._reason = false, "character_changed"
            end
        end
        if command._ok and memory.primary_idle_request and command.kind ~= "status" then
            command._ok, command._reason = false, memory.primary_idle_request._transaction_unknown
                and "transaction_unknown" or "idle_release_pending"
        end
        if command._ok and (retreat or bot.supply_requested)
            and (command.kind == "hunt" or command.kind == "follow" or command.kind == "travel" or command.kind == "move") then
            local resume_scoped = retreat and retreat.handoff_id and retreat.status == "arrived" and command.kind == "hunt"
            leave_supply_hold = retreat and (retreat.failed or resume_scoped) and not bot.supply_requested
                and retreat_observed and check_supply().status == "full"
            if not leave_supply_hold then command._ok, command._reason = false, "supply_protected" end
        end
        if command._ok and command.kind == "supply" then
            if memory.quick_move then command._ok, command._reason = false, "move_busy"
            elseif retreat and retreat.handoff_id and not retreat.failed then
                command._ok, command._reason = false, "supply_in_flight"
            end
        end
        if command._ok and command.kind == "move" then
            if not world.ready or world.map_id == nil or world.scene_generation == nil or character.hp == nil then
                command._ok, command._reason = false, "character_unavailable"
            elseif character.hp <= 0 then
                command._ok, command._reason = false, "character_dead"
            elseif bot.supply_inflight then
                command._ok, command._reason = false, "supply_busy"
            elseif context.shared then
                local tx = context.game.player.status().slots.transaction
                if tx.dispatched and tx.effect == "unknown" and tx.feedback_session_id == context.tick.script_id then
                    command._ok, command._reason = false, "transaction_unknown"
                end
            end
        end
        if command._ok and command.kind == "revive" and not command._revive_finished then
            if memory.revive_pending then
                command._ok, command._reason = false, "revive_busy"
            elseif not world.ready or character.hp == nil or not character.id then
                command._ok, command._reason = false, "character_unavailable"
            elseif character.hp > 0 then
                command._ok, command._reason = false, "character_alive"
            elseif character.hp ~= 0 then
                command._ok, command._reason = false, "character_unavailable"
            else
                memory.revive_pending = {command = command, character_id = character.id, started_at = now}
                bot.resident = {module = "recovery", status = "claiming", reason = "reviving"}
                deferred = true
            end
        elseif command._ok and not command._revive_finished and current_mode() == "dead"
            and command.kind ~= "status" and command.kind ~= "stop" and command.kind ~= "stay" then
            if command.kind == "follow" and (not command.target or command.target == "") then
                command._ok, command._reason = false, "target_required"
            elseif memory.revive_pending then
                command._ok, command._reason = false, "revive_busy"
            elseif character.hp ~= 0 or not character.id then
                command._ok, command._reason = false, "character_unavailable"
            else
                memory.revive_pending = {command = command, character_id = character.id, started_at = now}
                bot.resident = {module = "recovery", status = "claiming", reason = "reviving"}
                io_module.event(context, "revive", {id = command.id, reason = "revive_requested_by_command"})
                deferred = true
            end
        end
        if not deferred then
            if command._ok and command.kind ~= "revive" then
                command._ok, command._reason = state_module.apply(bot, command)
                if previous_mode == "dead" then bot.phase = "dead" end
            end
            if not command._ok then bot.last_error = command._reason end
            if command._ok and command.kind == "follow" then
                memory.follow_crossmap_defer, memory.follow_request_id = true, command.id
            end
            if command._ok then
                bot.last_command = command.kind
                if command.kind ~= "status" then bot.last_error = nil end
                if command.kind == "follow" then set_behavior("follow", command.target, command)
                elseif command.kind == "hunt" then set_behavior("hunt", nil, command)
                elseif command.kind == "stop" or command.kind == "stay" then set_behavior("idle", nil, command)
                elseif command.kind == "move" then set_behavior("idle", nil, command) end
                if command.kind == "stop" or command.kind == "stay" then
                    if memory.revive_pending then memory.revive_pending.cancelled = true end
                    memory.travel_suspended = true
                    memory.idle_rope_exit = nil
                    if bot.supply_requested then
                        io_module.event(context, "supply/command", {result = "error", reason = "operator_stopped",
                            request_id = bot.supply_requested, session_id = context.tick.script_id})
                        bot.supply_requested = nil
                        retreat = retreat or {reason = "command"}
                        memory.supply_retreat = retreat
                    end
                    if retreat then
                        retreat.cancelled = true
                        retreat.status, retreat.protection_reason = "stopped", "operator_stopped"
                        bot.target = nil
                        transition_mode("supply_hold", "operator_stopped")
                    end
                elseif leave_supply_hold then
                    memory.supply_retreat, memory.travel_suspended, memory.idle_rope_exit = nil, nil, nil
                    if retreat.resume_kind and not retreat.failed then
                        transition_mode(retreat.resume_kind, "supply_completed")
                        if retreat.resume_kind == "follow" then
                            bot.target = retreat.resume_target
                            memory.follow_crossmap_defer, memory.follow_request_id = true, command.id
                        elseif retreat.resume_kind == "idle" then
                            memory.travel_suspended = retreat.resume_suspended
                        end
                    end
                elseif command.kind == "hunt" then
                    memory.travel_suspended = nil
                end
            end
            if command._ok and (command.kind == "stop" or command.kind == "stay" or command.kind == "move"
                or (memory.quick_move and command.kind ~= "status" and command.kind ~= "revive")
                or current_mode() ~= previous_mode or bot.target ~= previous_target) then
                report_quick_move("cancelled")
                if command.kind == "move" then
                    memory.navigate_seq = (memory.navigate_seq or 0) + 1
                    memory.quick_move = {id = command.id, kind = command.move_kind, target = command.target,
                        path = command.route_path, deadline = now + 240, character_id = character.id,
                        generation = world.scene_generation, map_id = world.map_id,
                        nav_generation = memory.navigate_seq}
                    memory.travel_suspended = true
                end
                local refuge = memory.idle_guard and memory.idle_guard.refuge
                local on_idle_rope = previous_mode == "idle" and refuge and refuge.kind == "rope"
                    and memory.mover and memory.mover.on_rope == true
                local leave_idle_rope = on_idle_rope and current_mode() ~= "idle"
                local preserve_idle_rope = on_idle_rope and current_mode() == "idle"
                cancel_combat()
                abort_sweep()
                if leave_idle_rope then
                    memory.idle_rope_exit = {started = now, map_id = world.map_id,
                        scene_generation = world.scene_generation, rope = refuge.rope,
                        exit_platform = refuge.exit_platform, exit_y = refuge.exit_y}
                    context.game.player.jump(false)
                    context.game.player.move(nil, "x")
                    context.game.player.move("up")
                    memory.mover, memory.mover_attempt_generation = nil, nil
                elseif memory.mover and not preserve_idle_rope then
                    move.stop(memory.mover)
                end
                if memory.travel then travel.stop(memory.travel, context); memory.travel = nil end
                memory.travel_failed = nil
                memory.path_target, memory.navigation, memory.hunt_retry_at, memory.hunt_empty_since = nil, nil, nil, nil
                memory.hunt_action, memory.hunt_drop, memory.hunt_patrol = nil, nil, nil
                if not preserve_idle_rope then memory.idle_guard = nil end
            end
            local event_ok, event_error = io_module.event(context, "command/" .. tostring(command.kind or "invalid"), {
                id = command.id, kind = command.kind, target = command.target,
                source = command.source, ok = command._ok, reason = command._reason,
            })
            if not event_ok then bot.last_error = event_error end
            if current_mode() ~= previous_mode then
                io_module.event(context, "mode", {from = previous_mode, mode = current_mode(), reason = command.kind})
            end
            if command.kind == "status" then memory.force_publish = true end
            if command.kind == "supply" and command._ok then bot.supply_requested = command.id end
            if not command._skip_receipt then
                if command._ok and command.kind == "stop" and command.source == "cli" and command.session_id then
                    memory.primary_idle_request = command
                    command._defer_receipt = true
                elseif not command._intake_request_id then
                    intake.ack(context, command)
                end
            end
        end
        if not deferred and command._ok then publish_command_event(command) end
        -- T7：外部意图命令的应用/拒绝结果已确定，立即释放外部窗口；complete 之前
        -- intake.step 会持续返回该命令，早退路径下一 tick 重新插入，不会重复应用。
        if not deferred and command._intake_request_id then
            if not intake.complete(context, command) and not command._defer_receipt then
                intake.ack(context, command)
            end
        end
    end
    if #commands > 0 then memory.force_publish = true end
    local parked = memory.supply_retreat and memory.supply_retreat.handoff_id
        and memory.supply_retreat.status == "arrived"
    local marker
    if context.shared and context.survival_session_id and not memory.quick_move and not memory.travel
        and (not memory.supply_retreat or parked) and not bot.supply_requested then
        marker = workflow_window.read(memory.bot_root, context.game.world and context.game.world.instance_id,
            context.tick.script_id, character.id)
    end
    local supply_equipment = context.growth_sessions and parked and marker and marker.kind == "supply"
        and marker.equipment_ref and marker.scene_generation == world.scene_generation
        and marker.expires_at > os.time() and marker or nil
    if supply_equipment then workflow_hold = marker end
    -- T4.3 R2：成长窗口选择已由插件会话调度；主控只把会阻断窗口的业务状态发布
    -- 为 growth_blocked/workflow 事实，并观察 bot.growth_lane 决定是否让行。
    memory.growth_blocked = #commands > 0 or (marker ~= nil and not supply_equipment)
        or memory.quick_move ~= nil or memory.travel ~= nil or memory.binding_nav ~= nil
        or memory.revive_pending ~= nil or memory.primary_idle_request ~= nil
        or memory.primary_idle_release ~= nil or bot.supply_requested ~= nil
        or bot.supply_inflight ~= nil or (memory.supply_retreat ~= nil and not supply_equipment)
    memory.growth_workflow = supply_equipment
    local lane_fact = context.shared and context.shared.read("bot.growth_lane")
    local lane_value = lane_fact and lane_fact.value
    local lane_claim = type(lane_value) == "table" and type(lane_value.window) == "string" and lane_value or nil
    memory.growth_lane = {claim = lane_claim}
    if lane_claim then
        context.game.player.stop("owned")
        return publish(world)
    end
    if memory.primary_idle_request then
        local request = memory.primary_idle_request
        local confirmed = idle_release_confirmed()
        local expired = idle_expired(request)
        if confirmed or expired then
            local ok = confirmed == true and not expired
            finish_idle_receipt(request, ok, not ok and "idle_release_unconfirmed" or nil)
        end
        if confirmed then memory.primary_idle_request = nil
        else context.game.player.stop("owned") end
        return publish(world)
    end
    if memory.binding_nav and (memory.quick_move or memory.supply_retreat
        or bot.supply_requested or memory.travel_suspended or (current_mode() ~= "hunt" and current_mode() ~= "idle")) then
        release_binding()
    end
    local quick_move = memory.quick_move
    if quick_move then
        local reason = now >= quick_move.deadline and "move_timeout"
            or world.ready and character.id ~= quick_move.character_id and "character_changed"
        if reason then
            finish_quick_move(reason)
            publish(world)
            return
        end
        local nav_id = can_delegate and behavior_sessions.navigate
        local nav_worker = nav_id and context.tick.session_status(nav_id)
        if nav_worker and nav_worker.status == "running" and not nav_worker.error then
            -- R1e-2：navigate 会话按 bot.navigate_request 自主激活执行；主控只等结果。
            local result = navigation_result(quick_move)
            if result then
                if result.status == "failed" then
                    io_module.event(context, "navigate/failed", {
                        request_id = result.request_id, reason = result.reason,
                        map_id = world.map_id, target = quick_move.target,
                    })
                end
                finish_quick_move(result.status == "failed" and (result.reason or "target_unavailable") or nil)
            end
            publish(world)
            return
        end
    end
    if memory.primary_idle_release then
        if current_mode() ~= "idle" then
            memory.primary_idle_release = nil
        else
            if idle_release_confirmed() then memory.primary_idle_release = nil
            else context.game.player.stop("owned") end
            return publish(world)
        end
    end
    if current_mode() == "dead" then
        publish(world)
        return
    end

    if marker then
        if memory.workflow_token ~= marker.token then
            cancel_combat()
            abort_sweep()
            if memory.mover then move.stop(memory.mover) end
            memory.mover, memory.hunt_action, memory.hunt_drop, memory.hunt_patrol = nil, nil, nil, nil
            memory.workflow_token = marker.token
        end
        workflow_hold = marker
        if memory.binding_nav then release_binding() end
        context.game.player.stop("owned")
        if not memory.binding_nav and character.hp and character.hp > 0 then
            local claim = {kind = marker.kind, token = marker.token, request_id = marker.token,
                character_id = character.id, scene_generation = world.scene_generation,
                survival = context.survival_session_id,
                allow_input = not marker.equipment_ref and marker.scene_generation == world.scene_generation
                    and marker.expires_at > os.time()}
            for name, id in pairs(behavior_sessions) do claim[name] = id end
            for name, id in pairs(context.growth_sessions or {}) do claim[name] = id end
            context.shared.publish("bot.workflow_yield", claim, 600, "scene")
        else
            context.shared.publish("bot.workflow_yield", false, 600, "scene")
        end
        return publish(world)
    end
    if memory.workflow_token then
        memory.workflow_token = nil
        context.shared.publish("bot.workflow_yield", false, 600, "scene")
    end
    if parked then return publish(world) end

    local function report_retreat_failure(retreat, reason)
        retreat.failed = reason
        if memory.travel then travel.stop(memory.travel, context); memory.travel = nil end
        local previous = current_mode()
        if previous ~= "supply_hold" then
            transition_mode("supply_hold", reason)
            io_module.event(context, "mode", {from = previous, mode = "supply_hold", reason = reason})
        end
        retreat.status, retreat.protection_reason = retreat.cancelled and "stopped" or "holding", reason
        io_module.event(context, "supply/retreat", {map_id = world.map_id, goal = retreat.goal,
            reason = reason, result = "failed", session_id = context.tick.script_id, request_id = retreat.request_id})
        bot.supply_inflight = nil
        memory.force_publish = true
    end

    if memory.supply_retreat and memory.supply_retreat.cancelled and not memory.supply_retreat.failed then
        report_retreat_failure(memory.supply_retreat, "operator_stopped")
    end
    if bot.supply_requested then
        local request_id = bot.supply_requested
        bot.supply_requested, bot.supply_inflight = nil, request_id
        local low = check_supply()
        if low.status == "low" then
            local retreat = begin_retreat("command", request_id)
            low.session_id, low.request_id, low.map_id = context.tick.script_id, request_id, world.map_id
            low.handoff_id = retreat.handoff_id
            io_module.event(context, "supply/low", low)
            io_module.event(context, "supply/command", {result = "retreat", reason = low.reason,
                request_id = request_id, session_id = context.tick.script_id})
        elseif low.status == "full" or low.status == "not_configured" then
            local file = io.open((memory.bot_root or "/work/bot") .. "/plan.conf", "r")
            local text = file and file:read("*a") or ""
            if file then file:close() end
            local safe_map, count = nil, 0
            for line in text:gmatch("[^\r\n]+") do
                local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
                if key == "safe_map" then
                    count = count + 1
                    if value:match("^%d+$") then safe_map = tonumber(value) end
                end
            end
            if count == 1 and safe_map and retreat_observed and type(character.id) == "number"
                and character.id > 0 and world.map_id == safe_map then
                local retreat = begin_retreat("manual", request_id)
                retreat.goal = safe_map
                retreat.route = (memory.bot_root or "/work/bot") .. "/route.retreat.json"
                retreat.character_id, retreat.generation = character.id, world.scene_generation
                io_module.event(context, "supply/command", {result = "retreat", reason = "manual",
                    request_id = request_id, session_id = context.tick.script_id})
            else
                io_module.event(context, "supply/command", {result = low.status == "full" and "already_full" or "error",
                    reason = low.status == "not_configured" and low.reason or nil, request_id = request_id,
                    session_id = context.tick.script_id})
                bot.supply_inflight = nil
            end
        else
            local retreat = begin_retreat("command", request_id)
            report_retreat_failure(retreat, low.reason)
            io_module.event(context, "supply/command", {result = "error", reason = low.reason,
                request_id = request_id, session_id = context.tick.script_id})
        end
        memory.force_publish = true
    end

    -- R1c/R1d/R1e：自主行为会话收到 controller_state busy 后自行交回租约并放键；
    -- 主控直接动作前确认它已不是 normal 租约持有者。
    local function behavior_quiesced(kind, session_id)
        if not session_id then return true end
        local worker = context.tick.session_status(session_id)
        if not worker or worker.status ~= "running" then return true end
        local holder = arbiter.holder(context)
        if holder and holder.plugin == "behavior:" .. kind then return false end
        return worker.control_released == true
    end
    local function idle_quiesced()
        if not can_delegate_idle then return true end
        return behavior_quiesced("idle", idle_session)
    end
    local function hunt_quiesced()
        if not can_delegate then return true end
        return behavior_quiesced("hunt", behavior_sessions.hunt)
    end
    local function follow_quiesced()
        if not can_delegate then return true end
        return behavior_quiesced("follow", behavior_sessions.follow)
    end
    if (current_mode() ~= "idle" or memory.supply_retreat or not can_delegate_idle) and not idle_quiesced() then
        return publish(world)
    end

    -- 常驻层先于 follow/hunt/travel 等动态模式运行。常驻模块在 scheduler 外层节流；
    -- 生存、装备、AP、SP 事务接管期间直接阻断动态层，避免动作槽覆盖确认过程。
    mark("resident")
    -- T4.3 R2：插件主机托管运行时由独立会话负责生存/成长；主控不再运行 legacy
    -- resident 调度（首个 tick 的 bot.sessions 事实尚未发布时也不能抢跑养成事务）。
    local resident_result = hosted_runtime and {module = "none", status = "idle"}
        or resident.step(context, world)
    bot.resident = {
        module = resident_result.module or "none",
        status = resident_result.status or "idle",
        reason = resident_result.reason,
    }
    local resident_signature = table.concat({bot.resident.module, bot.resident.status,
        tostring(bot.resident.reason)}, "|")
    if memory.resident_signature ~= resident_signature then
        memory.resident_signature = resident_signature
        if bot.resident.status == "fault" or bot.resident.status == "unknown" then
            bot.last_error = bot.resident.reason
            io_module.event(context, "resident/" .. bot.resident.status, bot.resident)
            memory.force_publish = true
        end
    end
    local preserve_resident_action = resident_result.action_owned == true
    local preserve_resident_movement = resident_result.movement_owned == true
    if memory.equipment_takeover_active and resident_result.block_dynamic
        and resident_result.module ~= "equipment" then
        equipment.interrupt(context)
        memory.equipment_takeover_active = nil
    end
    local equipment_takeover = resident_result.module == "equipment" and resident_result.block_dynamic
    if equipment_takeover and not memory.equipment_takeover_active then
        abort_sweep(preserve_resident_action)
        if memory.mover then
            if preserve_resident_action then
                move.stop_preserving_action(memory.mover)
            else
                move.stop(memory.mover)
            end
            memory.mover = nil
        end
        if memory.travel then
            travel.suspend(memory.travel, context, preserve_resident_action)
        end
        memory.path_target, memory.navigation, memory.follow_rope_exit = nil, nil, nil
        memory.hunt_action, memory.hunt_drop, memory.hunt_patrol, memory.hunt_idle = nil, nil, nil, nil
        memory.travel_failed, memory.follow_crossmap_defer = nil, nil
        memory.equipment_takeover_active = true
    elseif not resident_result.block_dynamic then
        memory.equipment_takeover_active = nil
    end
    if resident_result.block_dynamic then
        local retreat = memory.supply_retreat
        if retreat and not retreat.cancelled then
            local reason = resident_result.reason or "sustain_unavailable"
            retreat.status, retreat.protection_reason = "waiting_observation", reason
            if not retreat.failed then
                retreat.observation_since = retreat.observation_since or now
                if now - retreat.observation_since >= 10 then report_retreat_failure(retreat, reason) end
            end
            if retreat.failed then
                memory.idle_guard, memory.idle_rope_exit = nil, nil
                memory.mover, memory.mover_attempt_generation = nil, nil
            end
        end
        memory.combat = nil
        metric_call("target", nil)
        -- 停止动态输入，保留 resident 本次提交的移动、物品或一次性事务。
        local p = context.game.player
        if not preserve_resident_movement then p.move(nil); p.jump(false) end
        p.skill(nil)
        p.pickup(false)
        if not preserve_resident_action then p.use_item(nil) end
        if memory.travel then
            memory.travel.graph, memory.travel.mover, memory.travel.path = nil, nil, nil
        end
        if current_mode() == "hunt" and memory.hunt_action then
            abort_sweep(preserve_resident_action)
            memory.mover, memory.mover_attempt_generation = nil, nil
            memory.hunt_action, memory.hunt_drop = nil, nil
        elseif current_mode() == "idle" and memory.idle_guard then
            local refuge = memory.idle_guard.refuge
            local holding_rope = refuge and refuge.kind == "rope" and memory.mover
                and memory.mover.on_rope == true and memory.mover.rope_index == refuge.rope
            if not holding_rope then
                cancel_combat(preserve_resident_action)
                memory.mover, memory.mover_attempt_generation, memory.idle_guard = nil, nil, nil
            end
        end
        publish(world)
        return
    end

    if memory.idle_rope_exit then
        local exit = memory.idle_rope_exit
        if memory.supply_retreat and not retreat_observed then
            context.game.player.stop("owned")
            memory.idle_rope_exit, memory.idle_guard, memory.mover, memory.mover_attempt_generation = nil, nil, nil, nil
            memory.supply_retreat.status, memory.supply_retreat.protection_reason = "waiting_observation", "world_unavailable"
            publish(world)
            return
        end
        local landing_platform
        if character.on_ground == true and memory.graph and memory.graph_generation == world.scene_generation then
            landing_platform = terrain.platform_at(memory.graph, character.x, character.y,
                memory.graph.model and memory.graph.model.stand_height)
        end
        if world.map_id ~= exit.map_id or world.scene_generation ~= exit.scene_generation then
            context.game.player.move(nil)
            memory.idle_rope_exit = nil
        elseif current_mode() == "dead" then
            context.game.player.move(nil)
            memory.idle_rope_exit = nil
        elseif landing_platform then
            context.game.player.move(nil)
            io_module.event(context, "idle/refuge", {
                result = landing_platform == exit.exit_platform and "left_rope" or "left_rope_fallback",
                rope = exit.rope, expected_platform = exit.exit_platform, platform = landing_platform,
                elapsed = now - exit.started,
            })
            memory.idle_rope_exit = nil
        elseif now - exit.started >= 8 then
            context.game.player.move(nil)
            local previous, exit_reason = current_mode(), "idle_rope_exit_timeout"
            bot.target = nil
            if memory.supply_retreat then
                memory.supply_retreat.status, memory.supply_retreat.protection_reason = "holding", exit_reason
            else
                transition_mode("idle", exit_reason)
                bot.last_error = exit_reason
            end
            memory.follow_crossmap_defer = nil
            memory.travel_suspended = true
            if exit.reason == "rope_threatened" then
                memory.idle_guard, memory.mover, memory.mover_attempt_generation = nil, nil, nil
            end
            io_module.event(context, "idle/recover", {reason = exit_reason, rope = exit.rope,
                expected_platform = exit.exit_platform})
            if previous ~= "idle" then
                io_module.event(context, "mode", {from = previous, mode = "idle", reason = exit_reason})
            end
            memory.idle_rope_exit = nil
            report_quick_move(exit_reason)
            publish(world)
            return
        elseif character.on_ground == true then
            context.game.player.move(nil)
            publish(world)
            return
        else
            context.game.player.jump(false)
            context.game.player.move(nil, "x")
            context.game.player.move("up")
            publish(world)
            return
        end
    end

    local follow_worker = can_delegate and behavior_sessions.follow and context.tick.session_status(behavior_sessions.follow)
    local follow_autonomous = current_mode() == "follow" and navigate.selector(bot.target) == nil
        and follow_worker and follow_worker.status == "running" and not follow_worker.error
    if current_mode() == "follow" then mark("follow") end
    if not follow_autonomous and follow_crossmap.step(context, world) then
        publish(world)
        return
    end

    if current_mode() == "travel" then
        mark("travel")
        -- 命令触发的召唤/跨图旅行会立刻由主控直接提交移动；自主 hunt/follow 会话
        -- 需要先收到 mode/busy 事实让出仲裁。
        if not hunt_quiesced() or not follow_quiesced() then
            publish(world)
            return
        end
        -- Summon travel: walk /work/bot/route.summon.json written by the bridge,
        -- then switch to follow for the caller that summoned us.
        if not world.ready or not world.map_id then
            context.game.player.stop("owned")
            publish(world)
            return
        end
        if quick_move then
            local target = tonumber(quick_move.target)
            if not memory.travel then
                if world.map_id == target then
                    finish_quick_move()
                    publish(world)
                    return
                end
                local expected = memory.bot_root .. "/routes/" .. quick_move.id .. ".json"
                local legs, goal
                if quick_move.path == expected then legs, goal = travel.load_route(expected) end
                if not legs or goal ~= target or legs[1].map ~= world.map_id then
                    finish_quick_move("route_unavailable")
                    publish(world)
                    return
                end
                memory.travel = travel.new(legs, goal)
            end
            local status, reason, event = travel.step(memory.travel, context, world)
            if event then io_module.event(context, "travel/" .. event.kind, event) end
            if status == "done" then
                finish_quick_move(world.map_id ~= target and "destination_unconfirmed" or nil)
            elseif status == "failed" then
                finish_quick_move(reason or "travel_failed")
            end
            publish(world)
            return
        end
        if not memory.travel then
            local legs, goal = travel.load_route((memory.bot_root or "/work/bot") .. "/route.summon.json")
            if not legs or not legs[1] or legs[1].map ~= world.map_id then
                bot.last_error = "summon_route_unavailable"
                local previous = current_mode()
                transition_mode("idle", bot.last_error)
                io_module.event(context, "mode", {from = previous, mode = "idle", reason = bot.last_error})
                memory.force_publish = true
                publish(world)
                return
            end
            memory.travel = travel.new(legs, goal)
            io_module.event(context, "summon", {result = "started", goal = goal, map_id = world.map_id})
        end
        local status, reason = travel.step(memory.travel, context, world)
        if status == "done" then
            travel.stop(memory.travel, context)
            memory.travel = nil
            local target = bot.target
            transition_mode("follow", "summon_arrived")
            bot.target = target
            io_module.event(context, "mode", {from = "travel", mode = "follow", reason = "summon_arrived"})
            local result_file = io.open((memory.bot_root or "/work/bot") .. "/summon-result.txt", "w")
            if result_file then result_file:write("arrived"); result_file:close() end
            memory.force_publish = true
        elseif status == "failed" then
            travel.stop(memory.travel, context)
            memory.travel = nil
            local error_reason = tostring(reason or "travel_failed")
            local previous = current_mode()
            transition_mode("idle", "summon_" .. error_reason)
            bot.last_error = "summon_" .. error_reason
            io_module.event(context, "mode", {from = previous, mode = "idle", reason = bot.last_error})
            local result_file = io.open((memory.bot_root or "/work/bot") .. "/summon-result.txt", "w")
            if result_file then result_file:write(error_reason); result_file:close() end
            memory.force_publish = true
        end
        publish(world)
        return
    end

    mark("supply")
    if (current_mode() == "hunt" or current_mode() == "follow" or current_mode() == "idle" and scoped_supply) and retreat_observed
        and not memory.supply_retreat and not memory.travel and not memory.binding_nav and not quick_move then
        local low = check_supply()
        if low.status == "low" then
            metric_call("observe", context, {ready = false})
            metric_call("target", nil)
            local retreat = begin_retreat("low", nil, "resident_supply")
            low.session_id, low.map_id, low.handoff_id = context.tick.script_id, world.map_id, retreat.handoff_id
            if retreat.resume_kind then low.version, low.automatic = 2, true end
            io_module.event(context, "supply/low", low)
        elseif current_mode() ~= "idle" and (low.status == "error" or low.reason == "supply_plan_required") then
            if memory.supply_observation_error ~= low.reason then
                low.session_id, low.map_id = context.tick.script_id, world.map_id
                io_module.event(context, "supply/error", low)
            end
            memory.supply_observation_error = low.reason
        else memory.supply_observation_error = nil end
    end

    mark("terrain")
    local scene = context.scene
    local terrain_scene = scene and scene.terrain
    local generation = world.scene_generation
    local defer_idle_refuge = false
    if memory.follow_rope_exit and (memory.graph_generation ~= generation or current_mode() ~= "follow") then
        context.game.player.move(nil)
        context.game.player.jump(false)
        memory.follow_rope_exit = nil
    end
    if memory.graph_generation ~= generation then
        defer_idle_refuge = memory.graph_generation ~= nil
        cancel_combat()
        abort_sweep()
        if memory.mover then move.stop(memory.mover) end
        memory.hunt_action, memory.hunt_drop, memory.hunt_patrol = nil, nil, nil
        memory.idle_guard, memory.idle_rope_exit = nil, nil
        memory.loot_abandoned, memory.loot_abandoned_scope = nil, nil
        memory.blocked, memory.hunt_failures = nil, nil
        memory.graph, memory.mover, memory.path_target, memory.follow_unreachable = nil, nil, nil, nil
        memory.graph_generation, memory.graph_attempt_generation, memory.mover_attempt_generation = nil, nil, nil
        memory.hunt_retry_at = nil
    end
    if generation ~= nil and memory.graph_generation ~= generation
        and memory.graph_attempt_generation ~= generation
        and terrain_scene and terrain_scene.status == "available" then
        memory.graph_attempt_generation = generation
        local graph, graph_error = terrain.build(terrain_scene.navigation)
        if graph then
            shortcut.attach(graph, world.map_id, terrain_scene.portals)
            memory.graph = graph
            memory.graph_generation = generation
        elseif graph_error ~= "not_implemented" then
            bot.last_error = graph_error or "terrain_build_failed"
            io_module.event(context, "error", {reason = bot.last_error})
        end
    end
    if current_mode() == "recover" and world.ready and terrain_scene and terrain_scene.status == "available"
        and memory.graph and memory.graph_generation == generation then
        local previous = current_mode()
        transition_mode("idle", "recovered")
        io_module.event(context, "mode", {from = previous, mode = "idle", reason = "terrain_ready"})
    end

    local tolerance = terrain_scene and terrain_scene.navigation and terrain_scene.navigation.model
        and terrain_scene.navigation.model.stand_height
    if memory.graph and world.character then
        local function set_platform(entity)
            if entity and entity.x ~= nil and entity.y ~= nil then
                entity.platform = terrain.platform_at(memory.graph, entity.x, entity.y, tolerance)
            end
        end
        set_platform(world.character)
        set_platform(world.owner)
        for _, mob in ipairs(world.mobs or {}) do set_platform(mob) end
        for _, drop in ipairs(world.drops or {}) do set_platform(drop) end
    end

    -- Terrain projection alone can also match an airborne character.
    if character.on_ground ~= true then world.metrics_complete = false end
    heat_projected = memory.graph_generation == generation and memory.graph ~= nil
    metric_call("observe", context, world)
    if memory.metrics then
        local platform = world.character and world.character.platform
        local visit = memory.metrics_visit
        if world.ready and world.map_id and generation and platform then
            if not visit or visit.map_id ~= world.map_id or visit.generation ~= generation or visit.platform ~= platform then
                metric_call("visit", {arrival_reason = visit and "platform_or_scene_changed" or nil,
                    exit_reason = visit and "platform_or_scene_changed" or nil, preserve_observation = true})
                memory.metrics_visit = {map_id = world.map_id, generation = generation, platform = platform}
            end
        else
            memory.metrics_visit = nil
        end
        if current_mode() ~= "hunt" or not world.ready or not memory.graph or memory.graph_generation ~= generation
            or memory.travel or memory.binding_nav then metric_call("target", nil) end
    end

    if memory.travel and not memory.supply_retreat and (not world.ready or not world.map_id) then
        context.game.player.stop("owned")
        memory.travel.graph, memory.travel.mover, memory.travel.path = nil, nil, nil
        publish(world)
        return
    end
    mark("supply")
    local supply_blocked
    if current_mode() == "idle" and not memory.supply_retreat and not memory.travel and not memory.binding_nav
        and not memory.travel_suspended and world.ready and world.map_id then
        local file = io.open((memory.bot_root or "/work/bot") .. "/plan.conf", "r")
        local plan = file and file:read("*a") or ""
        if file then file:close() end
        local hunt_map, safe_map
        for line in plan:gmatch("[^\r\n]+") do
            local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
            if key == "hunt_map" and value:match("^%d+$") then hunt_map = tonumber(value) end
            if key == "safe_map" and value:match("^%d+$") then safe_map = tonumber(value) end
        end
        if hunt_map or safe_map then
            local supply_guard = check_supply()
            if supply_guard.status == "low" or supply_guard.status == "error" or supply_guard.reason == "supply_plan_required" then
                context.game.player.stop("owned")
                local reason = supply_guard.reason
                local dangerous_map = (hunt_map ~= nil and world.map_id == hunt_map)
                    or (safe_map ~= nil and world.map_id ~= safe_map)
                local retreat_required = not scoped_supply and reason == "low" and dangerous_map
                local retreat = retreat_required and begin_retreat(reason, nil, "map_binding") or nil
                if retreat or memory.supply_guard_reason ~= reason or not memory.supply_guard_at
                    or now - memory.supply_guard_at >= 10 then
                    supply_guard.session_id = context.tick.script_id
                    supply_guard.map_id, supply_guard.goal, supply_guard.safe_map = world.map_id, hunt_map, safe_map
                    if reason == "low" then
                        supply_guard.travel_blocked = "supply_low"
                        supply_guard.handoff_id = retreat and retreat.handoff_id or nil
                        io_module.event(context, "supply/low", supply_guard)
                        io_module.event(context, "travel/wait", {reason = "supply_low", map_id = world.map_id,
                            goal = hunt_map, safe_map = safe_map, retreat = retreat_required})
                    else
                        io_module.event(context, "supply/error", supply_guard)
                    end
                    memory.supply_guard_at, memory.supply_guard_reason = now, reason
                end
                if retreat_required then
                    metric_call("observe", context, {ready = false})
                    metric_call("target", nil)
                else
                    supply_blocked = supply_guard
                end
            else
                memory.supply_guard_at, memory.supply_guard_reason = nil, nil
            end
        end
    end
    local kind, name
    if current_mode() == "follow" and not memory.supply_retreat then kind, name = navigate.selector(bot.target) end

    mark("terrain")
    local terrain_ready = world.ready and terrain_scene and terrain_scene.status == "available"
        and memory.graph and memory.graph_generation == generation
    local function ensure_mover()
        if memory.mover then return memory.mover end
        if memory.mover_attempt_generation == generation then return nil end

        memory.mover_attempt_generation = generation
        local mover, mover_error = move.new(memory.graph)
        memory.mover = mover
        if not mover and mover_error and mover_error ~= "not_implemented" then
            bot.last_error = mover_error
            io_module.event(context, "error", {reason = mover_error})
        end
        return memory.mover
    end

    if memory.supply_retreat then
        if not idle_quiesced() or not hunt_quiesced() or not follow_quiesced() or not release_binding() then
            return publish(world)
        end
        mark("travel")
        local retreat = memory.supply_retreat
        local player = context.game.player
        local function release_movement()
            if preserve_resident_action then
                player.move(nil)
                player.jump(false)
            else
                player.stop("owned")
            end
        end
        local function arrive()
            if memory.travel then travel.stop(memory.travel, context); memory.travel = nil end
            player.stop("owned")
            if retreat.handoff_id then
                local previous = retreat.release_requested
                retreat.release_requested = true
                local primary = current_primary()
                local owner = context.tick.session_status(context.tick.script_id)
                if not previous or not primary or primary.kind ~= "supply" or primary.status ~= "ready"
                    or primary.executor_session_id ~= context.tick.script_id or not owner or not owner.control_released
                    or context.tick.control_release_pending ~= false then return publish(world) end
                retreat.status, retreat.protection_reason = "arrived", nil
                transition_mode("supply_hold", "arrived")
                io_module.event(context, "supply/retreat", {map_id = world.map_id, goal = retreat.goal,
                    reason = retreat.reason, result = "arrived", session_id = context.tick.script_id,
                    survival_session_id = context.survival_session_id, handoff_mode = "scoped", handoff_id = retreat.handoff_id,
                    character_id = character.id, scene_generation = world.scene_generation, request_id = retreat.request_id,
                    version = retreat.resume_kind and 2 or nil, automatic = retreat.resume_kind and true or nil,
                    resume_kind = retreat.resume_kind})
                bot.supply_inflight = nil
                memory.force_publish = true
                return publish(world)
            end
            local growth_drained = growth_admission.retire_for_supply(context)
            local retire = {}
            for kind, id in pairs(behavior_sessions) do
                local status = context.tick.session_status(id)
                if not status or status.status == "running" or status.control_released ~= true then retire[kind] = id end
            end
            local behavior_draining = next(retire) ~= nil
            if behavior_draining then context.shared.publish("bot.behavior_retire", retire, 1000, "role") end
            if not growth_drained or behavior_draining then
                if not growth_drained then
                    retreat.status, retreat.protection_reason = "waiting_growth_handoff", "growth_release_pending"
                    memory.force_publish = true
                end
                return publish(world)
            end
            if context.survival_session_id ~= nil then
                local signaled, signal_error = survival_signal.publish(memory.bot_root or "/work/bot",
                    context.survival_session_id, retreat.goal, context.tick.script_id)
                if not signaled then
                    retreat.status, retreat.protection_reason = "waiting_survival_handoff", signal_error
                    if retreat.handoff_error ~= signal_error then
                        retreat.handoff_error = signal_error
                        bot.last_error = signal_error
                        io_module.event(context, "supply/retreat", {map_id = world.map_id, goal = retreat.goal,
                            reason = signal_error, result = "handoff_failed", session_id = context.tick.script_id,
                            survival_session_id = context.survival_session_id,
                            character_id = world.character and world.character.id, request_id = retreat.request_id})
                    end
                    memory.force_publish = true
                    publish(world)
                    return
                end
                retreat.handoff_error = nil
            end
            retreat.status, retreat.protection_reason = "arrived", nil
            io_module.event(context, "supply/retreat", {map_id = world.map_id, goal = retreat.goal,
                reason = retreat.reason, result = "arrived", session_id = context.tick.script_id,
                survival_session_id = context.survival_session_id,
                character_id = world.character and world.character.id, request_id = retreat.request_id})
            bot.supply_inflight = nil
            memory.force_publish = true
            publish(world)
            return "done", "supply_handoff"
        end
        if not retreat.failed and not retreat.route then
            retreat.route = (memory.bot_root or "/work/bot") .. "/route.retreat.json"
            local file = io.open((memory.bot_root or "/work/bot") .. "/plan.conf", "r")
            local text = file and file:read("*a") or ""
            if file then file:close() end
            for line in text:gmatch("[^\r\n]+") do
                local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
                if key == "safe_map" and value:match("^%d+$") then retreat.goal = tonumber(value) end
                if key == "retreat_route" and value ~= "" then retreat.route = value end
            end
            if not retreat.goal then report_retreat_failure(retreat, "safe_map_unavailable") end
        end
        if not retreat.failed and retreat.reason == "manual" and (not retreat_observed
            or world.map_id ~= retreat.goal or world.scene_generation ~= retreat.generation
            or character.id ~= retreat.character_id) then
            report_retreat_failure(retreat, "manual_scene_changed")
        end
        if not retreat.failed then
            local goal = retreat.goal
            if retreat_observed and retreat.scroll == nil and not memory.travel and world.map_id ~= goal then
                retreat.scroll = retreat.reason == "low"
                    and (return_scroll.match(world, goal, world.inventory_info, now) or false)
                    or false
            end
            local can_observe = retreat_observed and (world.map_id == goal or retreat.scroll
                or terrain_scene and terrain_scene.status == "available")
            if not can_observe then
                if memory.travel then travel.suspend(memory.travel, context, preserve_resident_action)
                else release_movement() end
                local reason = retreat_observed and "terrain_unavailable" or "world_unavailable"
                retreat.observation_since = retreat.observation_since or now
                retreat.status, retreat.protection_reason = "waiting_observation", reason
                if now - retreat.observation_since < 10 then publish(world); return end
                report_retreat_failure(retreat, reason)
            else
                retreat.observation_since = nil
                retreat.status, retreat.protection_reason = "withdrawing", nil
                if not memory.travel and not retreat.scroll and world.map_id == goal then return arrive() end
                if retreat.scroll then
                    local scroll = retreat.scroll
                    local status, reason = return_scroll.step(scroll, context, world, now)
                    if reason == "requested" and not retreat.scroll_announced then
                        retreat.scroll_announced = true
                        io_module.event(context, "supply/return_scroll", {map_id = world.map_id, goal = scroll.target_map,
                            item_id = scroll.item_id, saved_maps_lower_bound = scroll.saved_maps_lower_bound, result = "requested"})
                    elseif status == "fallback" then
                        io_module.event(context, "supply/return_scroll", {map_id = world.map_id, goal = scroll.target_map,
                            item_id = scroll.item_id, saved_maps_lower_bound = scroll.saved_maps_lower_bound, result = "fallback", reason = reason})
                        retreat.scroll = false
                    elseif status == "done" then
                        if world.map_id == goal and generation ~= scroll.source_generation then return arrive() end
                        report_retreat_failure(retreat, "destination_unconfirmed")
                    elseif status == "failed" then
                        io_module.event(context, "supply/return_scroll", {map_id = world.map_id, goal = scroll.target_map,
                            item_id = scroll.item_id, saved_maps_lower_bound = scroll.saved_maps_lower_bound, result = "failed", reason = reason})
                        report_retreat_failure(retreat, "return_scroll_" .. (reason or "failed"))
                    end
                    if status == "running" then publish(world); return end
                end
                if not retreat.failed and not memory.travel then
                    local legs, route_goal = travel.load_route(retreat.route, true)
                    local state, reason = travel.retreat_start(legs, route_goal, world.map_id, goal)
                    if not state then
                        report_retreat_failure(retreat, reason)
                    else
                        memory.travel = state
                        io_module.event(context, "supply/retreat", {map_id = world.map_id, goal = goal,
                            reason = retreat.reason, result = "started", session_id = context.tick.script_id,
                            request_id = retreat.request_id, leg = state.index})
                    end
                end
                if memory.travel then
                    local status, reason, event = travel.step(memory.travel, context, world)
                    if event and event.kind == "portal/confirmed" then
                        event.route = "supply_retreat"
                        io_module.event(context, "travel/portal/confirmed", event)
                    end
                    if status == "done" then
                        if world.map_id == goal then return arrive() end
                        report_retreat_failure(retreat, "destination_unconfirmed")
                    elseif status == "failed" then
                        report_retreat_failure(retreat, reason or "travel_failed")
                    end
                end
            end
        end
        if retreat.failed then
            if retreat.cancelled or (retreat.scroll and retreat.scroll.phase == "wait") then
                release_movement()
            elseif not (retreat_observed and terrain_ready) then
                if memory.mover then move.stop(memory.mover) end
                memory.idle_guard, memory.mover, memory.mover_attempt_generation = nil, nil, nil
                retreat.status, retreat.protection_reason = "waiting_observation",
                    retreat_observed and "terrain_unavailable" or "world_unavailable"
                release_movement()
            elseif not defer_idle_refuge then
                local status, reason = idle.step(context, world, memory.graph, ensure_mover, {refuge_only = true})
                retreat.status = status == "running" and "seeking_refuge"
                    or (reason == "safe_platform" or reason == "safe_rope") and "sheltered" or "holding"
                retreat.protection_reason = reason
            end
        end
        publish(world)
        return
    end

    if kind then
        mark("follow")
        if quick_move and context.game.dialog and context.game.dialog.dialog_open == true then
            finish_quick_move("dialog_open")
            publish(world)
            return
        end
        local status, reason = "wait", "terrain_unavailable"
        if terrain_ready or not quick_move then
            memory.navigation = memory.navigation or {generation = generation, map_id = world.map_id,
                instance_id = scene and scene.instance_id, started = now}
        end
        if terrain_ready then
            status, reason = navigate.step(context, world, memory.navigation, kind, name, ensure_mover)
        end
        if quick_move and status == "wait" and (reason == "terrain_unavailable" or reason == "movement_unavailable"
            or reason == "character_unavailable" or reason == "scene_identity_unknown"
            or (reason == "character_platform_unknown" and character.on_ground ~= true)) then
            quick_move.wait_since = quick_move.wait_since or now
            if now - quick_move.wait_since < 5 then
                context.game.player.move(nil)
                context.game.player.jump(false)
                publish(world)
                return
            end
        elseif quick_move then
            quick_move.wait_since = nil
        end
        if status ~= "moving" then
            local nav = memory.navigation or {started = now}
            io_module.event(context, "target/" .. status, {target = bot.target, reason = reason,
                map_id = world.map_id, scene_generation = generation, elapsed = now - nav.started,
                x = character.x, y = character.y, from = character.platform, to = nav.goal_platform,
                target_x = nav.goal_x, target_y = nav.goal_y, object_id = nav.object_id,
                vx = context.game.character and context.game.character.velocity and context.game.character.velocity.x})
            if quick_move then
                if status == "arrived" then finish_quick_move()
                else finish_quick_move(reason or "target_unavailable") end
            else
                if memory.mover then move.stop(memory.mover) end
                transition_mode("idle", reason)
                io_module.event(context, "mode", {from = "follow", mode = "idle", reason = reason})
                memory.navigation, memory.force_publish = nil, true
            end
        end
        publish(world)
        return
    end

    mark("travel")
    -- idle 和 hunt 均遵循地图绑定；显式 stop/stay 保持暂停。
    local plan_file = io.open((memory.bot_root or "/work/bot") .. "/plan.conf", "r")
    local plan_text = plan_file and plan_file:read("*a") or ""
    if plan_file then plan_file:close() end
    local hunt_map, route_path
    for line in plan_text:gmatch("[^\r\n]+") do
        local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if key == "hunt_map" and value:match("^%d+$") then hunt_map = tonumber(value) end
        if key == "route" and value ~= "" then route_path = value end
    end
    route_path = route_path or (memory.bot_root or "/work/bot") .. "/route.json"
    if memory.travel_plan ~= plan_text then
        release_binding()
        if memory.travel then travel.stop(memory.travel, context) end
        memory.travel, memory.travel_failed, memory.travel_plan = nil, nil, plan_text
    end
    if (current_mode() ~= "hunt" and current_mode() ~= "idle") or not hunt_map or memory.travel_suspended then
        if memory.travel then travel.stop(memory.travel, context); memory.travel = nil end
        memory.travel_failed = nil
    elseif supply_blocked then
        -- 补给计划不可用时不自动回狩猎图；继续执行 idle 自保。
        if memory.travel then travel.stop(memory.travel, context); memory.travel = nil end
        memory.travel_failed = nil
    elseif world.ready and world.map_id and (world.map_id ~= hunt_map or memory.travel or memory.binding_nav) then
        -- 回图/避险接管由主控直接执行：先投影 field 窗口，让自主行为插件让出仲裁。
        memory.controller_field = true
        if not idle_quiesced() or not hunt_quiesced() or not follow_quiesced() then return publish(world) end
        local refuge = memory.idle_guard and memory.idle_guard.refuge
        if current_mode() == "idle" and world.map_id ~= hunt_map and not memory.travel
            and refuge and refuge.kind == "rope" and memory.mover and memory.mover.on_rope == true then
            memory.idle_rope_exit = {started = now, map_id = world.map_id,
                scene_generation = world.scene_generation, rope = refuge.rope,
                exit_platform = refuge.exit_platform, exit_y = refuge.exit_y}
            memory.idle_guard, memory.mover, memory.mover_attempt_generation = nil, nil, nil
            context.game.player.skill(nil)
            context.game.player.jump(false)
            context.game.player.move(nil, "x")
            context.game.player.move("up")
            publish(world)
            return
        end
        local binding = memory.binding_nav
        local nav_id = can_delegate and behavior_sessions.navigate
        local nav_worker = nav_id and context.tick.session_status(nav_id)
        if binding then
            local result = navigation_result(binding)
            if result then
                if result.status == "failed" then
                    bot.last_error, memory.travel_failed = result.reason or "travel_failed", true
                    io_module.event(context, "navigate/failed", {
                        request_id = result.request_id, reason = result.reason,
                        map_id = world.map_id, goal = hunt_map,
                    })
                elseif world.map_id ~= hunt_map then
                    bot.last_error, memory.travel_failed = "destination_unconfirmed", true
                    io_module.event(context, "navigate/failed", {
                        request_id = result.request_id, reason = "destination_unconfirmed",
                        map_id = world.map_id, goal = hunt_map,
                    })
                end
                release_binding()
                return publish(world)
            end
            if nav_worker and nav_worker.status == "running" and not nav_worker.error then
                -- R1e-2：navigate 会话自主激活并跨图；主控等待结果。会话运行但长期
                -- 无结果（错过请求事实/卡住）时按超时降级，避免无人值守无限等待。
                if binding.started and now - binding.started >= 120 then
                    bot.last_error, memory.travel_failed = "navigate_timeout", true
                    io_module.event(context, "navigate/failed", {
                        request_id = binding.id, reason = "navigate_timeout",
                        map_id = world.map_id, goal = hunt_map,
                    })
                    release_binding()
                    return publish(world)
                end
                binding_authorized = true
                return publish(world)
            end
            -- navigate 会话缺席：主控直接接管同一请求。
            local legs, goal = travel.load_route(binding.path)
            release_binding()
            if legs and goal == hunt_map and legs[1] and legs[1].map == world.map_id then
                memory.travel = travel.new(legs, goal)
                io_module.event(context, "travel/start", {map_id = world.map_id, goal = goal})
            else
                abort_sweep()
                if memory.mover then move.stop(memory.mover); memory.mover = nil end
                memory.hunt_action, memory.hunt_drop, memory.hunt_patrol = nil, nil, nil
                context.game.player.stop("owned")
                bot.last_error, memory.travel_failed = "route_unavailable", true
            end
            return publish(world)
        end
        if not memory.travel and not memory.travel_failed and not terrain_ready then
            context.game.player.stop("owned")
            publish(world)
            return
        end
        if not memory.travel and not memory.travel_failed then
            local legs, goal = travel.load_route(route_path)
            if legs and goal == hunt_map and legs[1] and legs[1].map == world.map_id then
                abort_sweep()
                if memory.mover then move.stop(memory.mover); memory.mover = nil end
                context.game.player.stop("owned")
                memory.hunt_action, memory.hunt_drop, memory.hunt_patrol = nil, nil, nil
                if nav_worker and nav_worker.status == "running" and not nav_worker.error then
                    memory.binding_counter = (memory.binding_counter or 0) + 1
                    memory.navigate_seq = (memory.navigate_seq or 0) + 1
                    memory.binding_nav = {id = context.tick.script_id .. "-bound-" .. memory.binding_counter,
                        kind = "bound", target = tostring(goal), path = route_path,
                        map_id = world.map_id, generation = world.scene_generation,
                        character_id = character.id, nav_generation = memory.navigate_seq,
                        started = now}
                    binding_authorized = true
                else memory.travel = travel.new(legs, goal) end
                io_module.event(context, "travel/start", {map_id = world.map_id, goal = goal})
            else
                abort_sweep()
                if memory.mover then move.stop(memory.mover); memory.mover = nil end
                memory.hunt_action, memory.hunt_drop, memory.hunt_patrol = nil, nil, nil
                context.game.player.stop("owned")
                if not memory.travel_wait_at or now - memory.travel_wait_at >= 10 then
                    io_module.event(context, "travel/wait", {reason = "route_unavailable", map_id = world.map_id, goal = hunt_map})
                    memory.travel_wait_at = now
                end
            end
        end
        if memory.travel then
            local status, reason, event = travel.step(memory.travel, context, world)
            if event then
                local kind = event.kind
                event.kind = nil
                io_module.event(context, "travel/" .. kind, event)
            end
            if status == "failed" then
                bot.last_error, memory.travel_failed = reason, true
                travel.stop(memory.travel, context)
                memory.travel = nil
            elseif status == "done" then
                travel.stop(memory.travel, context)
                memory.travel, memory.travel_wait_at = nil, nil
            end
        else
            context.game.player.stop("owned")
        end
        publish(world)
        return
    end

    local field_worker_id = can_delegate and behavior_sessions[current_mode()]
    local field_worker = field_worker_id and context.tick.session_status(field_worker_id)
    local autonomous_hunt = current_mode() == "hunt" and terrain_ready and can_delegate
        and field_worker and field_worker.status == "running" and not field_worker.error
    if autonomous_hunt then
        -- R1d：hunt 会话自主激活；主控只读取该会话发布的投影做指标与热力采样，
        -- 不再委派 goal 或直接执行狩猎。
        local fact = context.shared.read("bot.field.hunt")
        local report = fact and fact.session_id == field_worker_id and fact.value
        if report then
            heat_target_id = report.heat_target_id
            local target
            for _, mob in ipairs(world.mobs or {}) do
                if mob.object_id == report.target_id then target = mob; break end
            end
            metric_call("target", target)
            local stuck = report.stuck_revision and tostring(generation) .. ":" .. report.stuck_revision
            if stuck and memory.field_last_stuck ~= stuck then
                memory.field_last_stuck = stuck
                metric_call("event", "stuck", {map_id = world.map_id, platform = report.stuck_platform,
                    unattributed = true})
            end
            if report.error then bot.last_error = report.error end
        else
            metric_call("target", nil)
        end
        context.game.player.stop("owned")
        return publish(world)
    end

    if follow_autonomous and world.ready then
        -- R1e：follow 会话按 controller_state 自主激活并自行提交动作；主控只读取
        -- 会话投影维护错误状态，不再委派 goal 或直接执行玩家跟随。
        local fact = context.shared.read("bot.field.follow")
        local report = fact and fact.session_id == behavior_sessions.follow and fact.value
        if report and report.error then bot.last_error = report.error end
        return publish(world)
    end

    if current_mode() == "idle" and terrain_ready then
        mark("idle")
        -- R1c：idle 会话自主激活并由仲裁授予动作窗口；主控不再委派、不重复执行。
        -- 仅当 idle 会话缺席（单会话回退或会话已结束）时由主控直接执行。
        local idle_worker = can_delegate_idle and context.tick.session_status(idle_session) or nil
        local idle_absent = not idle_worker or idle_worker.status ~= "running"
        -- Scene transitions can make graph reconstruction and refuge search land
        -- in the same tick. Defer only the fresh idle search; command handling
        -- and stale-route cancellation above still complete immediately.
        if idle_absent and not hosted_runtime and not defer_idle_refuge then
            idle.step(context, world, memory.graph, ensure_mover)
        end
        publish(world)
        return
    end

    if current_mode() == "hunt" then
        if hosted_runtime then
            -- 插件主机托管时行为会话负责执行；会话缺席的窗口由主机重启，主控只在
            -- 本 tick 停手等待，不直接接替狩猎。
            cancel_combat()
            context.game.player.stop("owned")
        elseif terrain_ready then
            mark("hunt")
            heat_target_id = hunt_phase.step(context, world, ensure_mover, abort_sweep, cancel_combat, metric_call)
        else cancel_combat() end
    elseif terrain_ready then
        if current_mode() == "follow" then mark("follow") end
        local direct_follow = not hosted_runtime or navigate.selector(bot.target) ~= nil
        if direct_follow then
            follow_phase.step(context, world, ensure_mover, tolerance)
        else
            context.game.player.stop("owned")
        end
    end
    publish(world)
end
