-- beidou-bot-input-contract: slots-v1
-- bot 主循环单次回调预算：GUI 宿主调度抖动和换图/规划/落盘叠加时实测可到 ~600ms。
-- 放宽到 1000ms 并改用 skip：偶发超限只中断当次调用，不终止长跑会话；异常持续卡死仍由宿主监控。
-- @tick.budget_ms 1000
-- @tick.overrun skip
local io_module = require("lib.io")
local state_module = require("lib.state")
local world_module = require("lib.world")
local mob_hp = require("lib.mob_hp")
local terrain = require("lib.terrain")
local shortcut = require("lib.shortcut")
local move = require("lib.move")
local follow = require("lib.follow")
local follow_crossmap = require("lib.follow_crossmap")
local navigate = require("lib.target")
local combat = require("lib.combat")
local resident = require("lib.resident")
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
    end

    local bot = memory.bot
    local behavior_sessions = context.behavior_sessions or {}
    local idle_session = behavior_sessions.idle
    local idle_authorized = false
    local resident_config = bot.config or defaults
    local can_delegate = resident_config.resident_equipment_enabled == 0
        and resident_config.resident_ap_enabled == 0 and resident_config.resident_sp_enabled == 0
    local can_delegate_idle = idle_session and can_delegate
    local now = context.tick.time
    local profile_mark = context.tick.profile_mark
    local current_phase = "entry"
    local function current_primary()
        local coordinator = context.shared.read("bot.primary_goal")
        local goal = coordinator and coordinator.session_id == "resident-primary-goal" and coordinator.value
        if goal and (goal.controller_session_id or goal.executor_session_id) == context.tick.script_id then return goal end
    end
    local function primary_ready(kind, id)
        local goal = current_primary()
        return goal and goal.request_id == id and goal.kind == kind and goal.status == "ready"
    end
    local function delegate_released(id)
        local worker = context.tick.session_status(id)
        local goal = current_primary()
        return worker and worker.control_released == true and goal and goal.status == "ready"
            and goal.executor_session_id ~= id
    end
    local function mark(phase)
        current_phase = phase
        if profile_mark then profile_mark(phase) end
    end
    local function report_quick_move(reason)
        local request = memory.quick_move
        if not request then return end
        memory.quick_move, memory.primary_move_handoff = nil, nil
        if not io_module.move_result(context, request.id, reason) then
            io_module.event(context, "error", {reason = "move_result_write_failed", id = request.id})
        end
        io_module.event(context, "move/result", {id = request.id, kind = request.kind, target = request.target,
            reason = reason or "arrived"})
    end
    local function finish_quick_move(reason)
        local previous = bot.mode
        if memory.travel then travel.stop(memory.travel, context) end
        if memory.mover then move.stop(memory.mover) end
        local released, release_reason = context.game.player.stop("owned")
        reason = reason or (not released and (release_reason or "player_stop_failed") or nil)
        memory.travel, memory.navigation = nil, nil
        state_module.transition(bot, "idle", reason or "arrived")
        if context.shared then memory.primary_idle_release = true end
        bot.target, bot.path, bot.last_error = nil, nil, reason
        memory.force_publish = true
        io_module.event(context, "mode", {from = previous, mode = "idle", reason = reason or "arrived"})
        report_quick_move(reason)
    end
    local metric_call, metrics_sampled
    local heat_projected, heat_target_id
    local function publish(current_world)
        mark("publish")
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
        if bot.mode == "hunt" or previous_visit or memory.hunt_visit_candidate then
            local reason
            if bot.mode == "dead" then reason = "death"
            elseif memory.supply_retreat then reason = "retreat"
            elseif bot.mode ~= "hunt" then reason = "mode_changed"
            elseif memory.travel then reason = "travel" end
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
        if context.shared and current_world.ready then
            local request = memory.primary_idle_request
            local kind = request and "idle" or memory.quick_move and "navigate"
                or (bot.mode == "retreat" or bot.mode == "supply_hold") and "supply"
                or bot.mode == "travel" and "navigate"
                or (bot.mode == "hunt" or bot.mode == "follow") and bot.mode or "idle"
            local quick = memory.quick_move
            local idle_delegate = idle_authorized and kind == "idle" and idle_session or nil
            local nav_delegate = kind == "navigate" and quick and not quick.delegate_revoked and quick.delegate_session_id or nil
            if idle_delegate then memory.had_idle_delegate = true end
            if nav_delegate then memory.nav_delegate_to_release = nav_delegate end
            context.shared.publish("bot.primary_executor", {
                kind = kind,
                delegate_session_id = idle_delegate or nav_delegate,
                target = quick and quick.target or bot.target,
                request_id = request and request.id or quick and quick.id,
                move_kind = nav_delegate and quick.kind or nil,
                deadline = nav_delegate and quick.deadline or nil,
                route_path = nav_delegate and quick.path or nil,
                status = request and request._transaction_unknown and "transaction_unknown" or nil,
            }, 3000, "role")
        end
        return io_module.publish(context, current_world, now)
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
    if memory_reconcile_enabled and world and world.ready and world.character then
        -- 客户端观察为唯一权威：启动/运行中以 live 覆盖 memory 冲突字段并发布修复事件
        local live = {
            mode = bot.mode, map_id = world.map_id, level = world.character.level,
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
        local inventory = context.game.inventory
        local items = inventory and inventory.status == "ok" and type(inventory.items) == "table"
            and world.inventory or nil
        return supply.check(memory.bot_root or "/work/bot", items)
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
        bot.target, bot.path = nil, nil
        local previous = bot.mode
        state_module.transition(bot, "retreat", reason)
        io_module.event(context, "mode", {from = previous, mode = "retreat", reason = reason})
        memory.supply_retreat = {reason = reason, request_id = request_id, source = source, status = "withdrawing"}
        memory.force_publish = true
        return memory.supply_retreat
    end

    local character = world.character or {}
    local retreat_observed = world.ready and type(world.map_id) == "number" and type(world.scene_generation) == "number"
        and type(character.x) == "number" and type(character.y) == "number"
        and type(character.hp) == "number" and character.hp > 0
    if character.hp ~= nil and character.hp <= 0 and bot.mode ~= "dead" then
        local previous = bot.mode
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
        state_module.transition(bot, "dead", "hp_zero")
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
    local function finish_idle_receipt(request, ok, reason)
        if request._receipt_reported then return end
        request._receipt_reported = true
        memory.pending_receipts = memory.pending_receipts or {}
        memory.pending_receipts[#memory.pending_receipts + 1] = {
            id = request.id, _path = request._path, _ok = ok, _reason = reason,
        }
        memory.force_publish = true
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
            table.insert(commands, 1, idle_request)
        else
            for _, command in ipairs(commands) do
                if not command._skip_receipt then finish_idle_receipt(command, false, "transaction_unknown") end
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
    if bot.mode == "dead" and world.ready and character.hp and character.hp > 0
        and character.id and world.map_id and character.x and character.y then
        state_module.transition(bot, "recover", "revived")
        io_module.event(context, "mode", {from = "dead", mode = "recover", reason = "revived"})
        memory.force_publish = true
    end

    for _, command in ipairs(commands) do
        local previous_mode, previous_target = bot.mode, bot.target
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
            leave_supply_hold = retreat and retreat.failed and not bot.supply_requested
                and retreat_observed and check_supply().status == "full"
            if not leave_supply_hold then command._ok, command._reason = false, "supply_protected" end
        end
        if command._ok and command.kind == "supply" and memory.quick_move then
            command._ok, command._reason = false, "move_busy"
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
        elseif command._ok and not command._revive_finished and bot.mode == "dead"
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
                if previous_mode == "dead" then bot.mode = "dead" end
            end
            if not command._ok then bot.last_error = command._reason end
            if command._ok and command.kind == "follow" then
                memory.follow_crossmap_defer = true
            end
            if command._ok then
                bot.last_command = command.kind
                if command.kind ~= "status" then bot.last_error = nil end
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
                        state_module.transition(bot, "supply_hold", "operator_stopped")
                    end
                elseif leave_supply_hold then
                    memory.supply_retreat, memory.travel_suspended, memory.idle_rope_exit = nil, nil, nil
                elseif command.kind == "hunt" then
                    memory.travel_suspended = nil
                end
            end
            if command._ok and (command.kind == "stop" or command.kind == "stay" or command.kind == "move"
                or (memory.quick_move and command.kind ~= "status" and command.kind ~= "revive")
                or bot.mode ~= previous_mode or bot.target ~= previous_target) then
                report_quick_move("cancelled")
                if command.kind == "move" then
                    memory.quick_move = {id = command.id, kind = command.move_kind, target = command.target,
                        path = command.route_path, deadline = now + 240, character_id = character.id,
                        generation = world.scene_generation, map_id = world.map_id}
                    local candidate = can_delegate and behavior_sessions.navigate
                    local worker = candidate and context.tick.session_status(candidate)
                    if worker and worker.status == "running" then memory.quick_move.delegate_session_id = candidate end
                    memory.travel_suspended = true
                    if context.shared then memory.primary_move_handoff = command.id end
                end
                local refuge = memory.idle_guard and memory.idle_guard.refuge
                local on_idle_rope = previous_mode == "idle" and refuge and refuge.kind == "rope"
                    and memory.mover and memory.mover.on_rope == true
                local leave_idle_rope = on_idle_rope and bot.mode ~= "idle"
                local preserve_idle_rope = on_idle_rope and bot.mode == "idle"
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
            if bot.mode ~= previous_mode then
                io_module.event(context, "mode", {from = previous_mode, mode = bot.mode, reason = command.kind})
            end
            if command.kind == "status" then memory.force_publish = true end
            if command.kind == "supply" and command._ok then bot.supply_requested = command.id end
            if not command._skip_receipt then
                if command._ok and command.kind == "stop" and command.source == "cli" and command.session_id then
                    memory.primary_idle_request = command
                else
                    memory.pending_receipts = memory.pending_receipts or {}
                    memory.pending_receipts[#memory.pending_receipts + 1] = command
                end
            end
        end
    end
    if #commands > 0 then memory.force_publish = true end
    if memory.primary_idle_request then
        local request = memory.primary_idle_request
        local confirmed = primary_ready("idle", request.id)
        local expired = idle_expired(request)
        if confirmed or expired then
            local ok = confirmed == true and not expired
            finish_idle_receipt(request, ok, not ok and "idle_release_unconfirmed" or nil)
        end
        if confirmed then memory.primary_idle_request = nil
        else context.game.player.stop("owned") end
        return publish(world)
    end
    if memory.primary_move_handoff then
        if now >= memory.quick_move.deadline then
            if memory.quick_move.delegate_session_id then
                memory.quick_move.delegate_revoked, memory.quick_move.delegate_result = true, "move_release_unconfirmed"
                memory.primary_move_handoff = nil
            else finish_quick_move("move_release_unconfirmed") end
        elseif primary_ready("navigate", memory.primary_move_handoff) then memory.primary_move_handoff = nil
        else context.game.player.stop("owned") end
        return publish(world)
    end
    local quick_move = memory.quick_move
    if quick_move then
        local reason = now >= quick_move.deadline and "move_timeout"
            or world.ready and character.id ~= quick_move.character_id and "character_changed"
            or quick_move.kind ~= "map" and world.ready and (world.map_id ~= quick_move.map_id
                or world.scene_generation ~= quick_move.generation) and "scene_changed"
        local delegate = quick_move.delegate_session_id
        if delegate then
            if not quick_move.delegate_revoked then
                local worker = context.tick.session_status(delegate)
                local goal = current_primary()
                local fact = context.shared.read("bot.navigate_result")
                local result = fact and fact.session_id == delegate and fact.value
                if reason or worker and worker.status ~= "running" then
                    quick_move.delegate_revoked = true
                    quick_move.delegate_result = reason or "navigate_session_ended"
                elseif goal and goal.status == "ready" and goal.executor_session_id == delegate
                    and goal.request_id == quick_move.id and result and result.request_id == quick_move.id
                    and result.generation == goal.generation and (result.status == "arrived" or result.status == "failed") then
                    quick_move.delegate_revoked = true
                    quick_move.delegate_result = result.status == "failed" and (result.reason or "target_unavailable") or nil
                end
            end
            if quick_move.delegate_revoked and delegate_released(delegate) then
                memory.nav_delegate_to_release = nil
                finish_quick_move(quick_move.delegate_result)
            end
            return publish(world)
        elseif reason then
            finish_quick_move(reason)
            publish(world)
            return
        end
    end
    if memory.nav_delegate_to_release then
        if not delegate_released(memory.nav_delegate_to_release) then return publish(world) end
        memory.nav_delegate_to_release = nil
    end
    if memory.primary_idle_release then
        if bot.mode ~= "idle" then
            memory.primary_idle_release = nil
        else
            if primary_ready("idle", nil) then memory.primary_idle_release = nil
            else context.game.player.stop("owned") end
            return publish(world)
        end
    end
    if bot.mode == "dead" then
        publish(world)
        return
    end

    local function report_retreat_failure(retreat, reason)
        retreat.failed = reason
        if memory.travel then travel.stop(memory.travel, context); memory.travel = nil end
        local previous = bot.mode
        if previous ~= "supply_hold" then
            state_module.transition(bot, "supply_hold", reason)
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
            low.session_id, low.request_id, low.map_id = context.tick.script_id, request_id, world.map_id
            io_module.event(context, "supply/low", low)
            begin_retreat("command", request_id)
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

    local function idle_released()
        if not memory.had_idle_delegate then return true end
        if not delegate_released(idle_session) then return false end
        memory.had_idle_delegate = nil
        return true
    end
    if (bot.mode ~= "idle" or memory.supply_retreat or not can_delegate_idle) and not idle_released() then
        return publish(world)
    end

    -- 常驻层先于 follow/hunt/travel 等动态模式运行。常驻模块在 scheduler 外层节流；
    -- 生存、装备、AP、SP 事务接管期间直接阻断动态层，避免动作槽覆盖确认过程。
    mark("resident")
    local resident_result = resident.step(context, world)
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
        if bot.mode == "hunt" and memory.hunt_action then
            abort_sweep(preserve_resident_action)
            memory.mover, memory.mover_attempt_generation = nil, nil
            memory.hunt_action, memory.hunt_drop = nil, nil
        elseif bot.mode == "idle" and memory.idle_guard then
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
        elseif bot.mode == "dead" then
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
            local previous, exit_reason = bot.mode, "idle_rope_exit_timeout"
            bot.target = nil
            if memory.supply_retreat then
                memory.supply_retreat.status, memory.supply_retreat.protection_reason = "holding", exit_reason
            else
                state_module.transition(bot, "idle", exit_reason)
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

    if bot.mode == "follow" then mark("follow") end
    if follow_crossmap.step(context, world) then
        publish(world)
        return
    end

    if bot.mode == "travel" then
        mark("travel")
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
                local previous = bot.mode
                state_module.transition(bot, "idle", bot.last_error)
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
            state_module.transition(bot, "follow", "summon_arrived")
            bot.target = target
            io_module.event(context, "mode", {from = "travel", mode = "follow", reason = "summon_arrived"})
            local result_file = io.open((memory.bot_root or "/work/bot") .. "/summon-result.txt", "w")
            if result_file then result_file:write("arrived"); result_file:close() end
            memory.force_publish = true
        elseif status == "failed" then
            travel.stop(memory.travel, context)
            memory.travel = nil
            local error_reason = tostring(reason or "travel_failed")
            local previous = bot.mode
            state_module.transition(bot, "idle", "summon_" .. error_reason)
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
    if bot.mode == "hunt" and world.ready and not memory.supply_retreat then
        local low = check_supply()
        if low.status == "low" or low.status == "error" then
            metric_call("observe", context, {ready = false})
            metric_call("target", nil)
            low.session_id = context.tick.script_id
            low.map_id = world.map_id
            io_module.event(context, low.status == "low" and "supply/low" or "supply/error", low)
            local retreat = begin_retreat(low.reason)
            if low.status == "error" then report_retreat_failure(retreat, low.reason) end
        end
    end

    mark("terrain")
    local scene = context.scene
    local terrain_scene = scene and scene.terrain
    local generation = world.scene_generation
    local defer_idle_refuge = false
    if memory.follow_rope_exit and (memory.graph_generation ~= generation or bot.mode ~= "follow") then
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
    if bot.mode == "recover" and world.ready and terrain_scene and terrain_scene.status == "available"
        and memory.graph and memory.graph_generation == generation then
        local previous = bot.mode
        state_module.transition(bot, "idle", "recovered")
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
        if bot.mode ~= "hunt" or not world.ready or not memory.graph or memory.graph_generation ~= generation
            or memory.travel then metric_call("target", nil) end
    end

    if memory.travel and not memory.supply_retreat and (not world.ready or not world.map_id) then
        context.game.player.stop("owned")
        memory.travel.graph, memory.travel.mover, memory.travel.path = nil, nil, nil
        publish(world)
        return
    end
    mark("supply")
    local supply_blocked
    if bot.mode == "idle" and not memory.supply_retreat and not memory.travel and not memory.travel_suspended
        and world.ready and world.map_id then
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
            if supply_guard.status == "low" or supply_guard.status == "error" then
                context.game.player.stop("owned")
                local reason = supply_guard.reason
                local dangerous_map = (hunt_map ~= nil and world.map_id == hunt_map)
                    or (safe_map ~= nil and world.map_id ~= safe_map)
                local retreat_required = reason == "low" and dangerous_map
                if memory.supply_guard_reason ~= reason or not memory.supply_guard_at
                    or now - memory.supply_guard_at >= 10 then
                    supply_guard.session_id = context.tick.script_id
                    supply_guard.map_id, supply_guard.goal, supply_guard.safe_map = world.map_id, hunt_map, safe_map
                    if reason == "low" then
                        supply_guard.travel_blocked = "supply_low"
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
                    begin_retreat(reason, nil, "map_binding")
                else
                    supply_blocked = supply_guard
                end
            else
                memory.supply_guard_at, memory.supply_guard_reason = nil, nil
            end
        end
    end
    local kind, name
    if bot.mode == "follow" and not memory.supply_retreat then kind, name = navigate.selector(bot.target) end

    if supply_blocked then
        publish(world)
        return
    end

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
        if not idle_released() then return publish(world) end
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
            local retire = {}
            for kind, id in pairs(behavior_sessions) do
                local status = context.tick.session_status(id)
                if not status or status.status == "running" or status.control_released ~= true then retire[kind] = id end
            end
            if next(retire) then
                context.shared.publish("bot.behavior_retire", retire, 1000, "role")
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
                state_module.transition(bot, "idle", reason)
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
        if memory.travel then travel.stop(memory.travel, context) end
        memory.travel, memory.travel_failed, memory.travel_plan = nil, nil, plan_text
    end
    if (bot.mode ~= "hunt" and bot.mode ~= "idle") or not hunt_map or memory.travel_suspended then
        if memory.travel then travel.stop(memory.travel, context); memory.travel = nil end
        memory.travel_failed = nil
    elseif world.ready and world.map_id and (world.map_id ~= hunt_map or memory.travel) then
        if not idle_released() then return publish(world) end
        local refuge = memory.idle_guard and memory.idle_guard.refuge
        if bot.mode == "idle" and world.map_id ~= hunt_map and not memory.travel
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
                memory.travel = travel.new(legs, goal)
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

    local function loot_step(drop, mover)
        local edge = mover.edges and mover.edges[mover.index or 1]
        local key = edge and edge.from and edge.to and tostring(edge.from) .. ":" .. tostring(edge.to)
        local was_blocked = key and memory.blocked and memory.blocked[key]
        local status, reason = loot.step(context, world, drop, mover)
        if not key then
            edge = mover.edges and mover.edges[mover.index or 1]
            key = edge and edge.from and edge.to and tostring(edge.from) .. ":" .. tostring(edge.to)
        end
        if status == "failed" and key and not was_blocked and memory.blocked
            and (reason == "landing_mismatch" or reason == "timeout" or reason == "no_progress"
                or reason == "rope_mismatch") then
            memory.blocked[key] = nil
        end
        return status, reason
    end

    if bot.mode == "idle" and terrain_ready then
        mark("idle")
        -- Scene transitions can make graph reconstruction and refuge search land
        -- in the same tick. Defer only the fresh idle search; command handling
        -- and stale-route cancellation above still complete immediately.
        if can_delegate_idle then
            local worker = context.tick.session_status(idle_session)
            if worker and worker.status == "running" then
                idle_authorized = true
            elseif idle_released() and not defer_idle_refuge then
                idle.step(context, world, memory.graph, ensure_mover)
            end
        elseif not defer_idle_refuge then
            idle.step(context, world, memory.graph, ensure_mover)
        end
        publish(world)
        return
    end

    if bot.mode == "hunt" and not terrain_ready then cancel_combat() end
    if bot.mode == "hunt" and terrain_ready then
        mark("hunt")
        local star_jump = memory.hunt_action == "combat" and memory.combat and memory.combat.star_jump
        -- Keep navigation edges intact in flight. Combat-owned jumps must get the airborne tick.
        if character.on_ground == false and memory.mover and memory.hunt_action and not star_jump then
            if memory.mover.status == "running" then
                if memory.combat and memory.combat.pulse_at then
                    context.game.player.skill(nil)
                    memory.combat.pulse_at = nil
                end
                move.step(memory.mover, context, world)
            elseif memory.hunt_action == "combat" then
                cancel_combat()
            end
            publish(world)
            return
        end
        if character.on_ground and memory.mover and memory.mover.status == "failed" then
            if memory.hunt_action == "patrol" then
                hunt.step(context, world, memory.graph, memory.mover)
                publish(world)
                return
            elseif memory.hunt_action == "loot" and memory.hunt_drop then
                loot_step(memory.hunt_drop, memory.mover)
                memory.hunt_drop = nil
                publish(world)
                return
            end
        end
        local scope = tostring(world.map_id) .. ":" .. tostring(generation)
        if memory.hunt_blocked_scope ~= scope then
            memory.blocked, memory.hunt_failures, memory.hunt_blocked_scope = nil, nil, scope
            memory.hunt_last_platform, memory.hunt_idle = nil, nil
        end
        if character.on_ground and character.platform then
            local edge = memory.mover and memory.mover.status == "running" and memory.mover.edges
                and memory.mover.edges[memory.mover.index or 1]
            local expected_landing = edge and edge.to == character.platform
                and (memory.hunt_action == "patrol" or memory.hunt_action == "combat"
                    and memory.combat and memory.combat.moving == "perch")
            if memory.hunt_last_platform and memory.hunt_last_platform ~= character.platform and not expected_landing then
                abort_sweep()
                if memory.mover and memory.mover.status == "running" then move.stop(memory.mover) end
                io_module.event(context, "hunt/recover", {reason = "platform_changed",
                    from = memory.hunt_last_platform, to = character.platform})
                memory.hunt_patrol, memory.hunt_failures, memory.hunt_action, memory.hunt_drop = nil, 0, nil, nil
                memory.hunt_idle = nil
            end
            memory.hunt_last_platform = character.platform
        end
        local local_only = (memory.hunt_failures or 0) >= 3
            or memory.hunt_patrol and memory.hunt_patrol.fallback_until and now < memory.hunt_patrol.fallback_until
        if memory.loot_abandoned_scope ~= scope then
            memory.loot_abandoned, memory.loot_abandoned_scope = {}, scope
        end
        -- 经过掉落物时优先顺手捡；已经起跳的战斗先结束本次跳镖。
        local priority_drop
        if not star_jump and character.on_ground == true and type(world.drops) == "table" and #world.drops > 0 then
            priority_drop = loot.select(world, {local_only = true, radius = 60,
                abandoned = memory.loot_abandoned, context = context})
        end
        local mob, perch
        if star_jump then
            mob = star_jump.target
        elseif not priority_drop then
            mob, perch = combat.select(world, {hunt = true, platform_only = local_only,
                config = bot.config or defaults, graph = memory.graph, context = context})
        end
        metric_call("target", mob)
        local drop
        if priority_drop then drop = priority_drop end
        if not mob and not drop then
            local route = {}
            if memory.hunt_action == "patrol" and memory.mover and memory.mover.edges then
                for _, edge in ipairs(memory.mover.edges) do route[edge.to] = true end
            end
            local options = {graph = memory.graph, route_platforms = route, abandoned = memory.loot_abandoned,
                local_only = local_only, context = context}
            if memory.hunt_drop then
                for _, observed in ipairs(world.drops or {}) do
                    if observed.object_id == memory.hunt_drop.object_id then
                        local filtered = {character = world.character, owner = world.owner, mobs = world.mobs,
                            map_id = world.map_id, scene_generation = world.scene_generation,
                            inventory_info = world.inventory_info, nearby_drops = world.drops, drops = {observed}}
                        drop = loot.select(filtered, options)
                        break
                    end
                end
                if not drop and not memory.loot_abandoned[memory.hunt_drop.object_id]
                    and memory.mover and memory.mover.loot and memory.mover.loot.pickup_requested then
                    drop = memory.hunt_drop
                end
            end
            drop = drop or loot.select(world, options)
        end
        if not mob and not drop and character.on_ground and character.platform
            and type(character.x) == "number" and type(character.y) == "number"
            and not (context.game.character or {}).attacking then
            local idle = memory.hunt_idle
            if not idle or idle.platform ~= character.platform
                or math.abs(character.x - idle.x) >= 5 or math.abs(character.y - idle.y) >= 5 then
                memory.hunt_idle = {x = character.x, y = character.y, platform = character.platform, since = now}
            elseif now - idle.since >= 10 then
                if memory.mover and memory.mover.status == "running" then move.stop(memory.mover) end
                io_module.event(context, "hunt/stalled", {platform = character.platform, seconds = now - idle.since})
                metric_call("event", "stuck", {map_id = world.map_id, platform = character.platform, unattributed = true})
                memory.hunt_patrol, memory.hunt_failures, memory.hunt_action = nil, 0, nil
                memory.hunt_idle = {x = character.x, y = character.y, platform = character.platform, since = now}
            end
        else
            memory.hunt_idle = nil
        end
        local action = mob and "combat" or drop and "loot" or "patrol"
        if memory.hunt_action and memory.hunt_action ~= action then
            if memory.mover then
                abort_sweep()
                move.stop(memory.mover)
                memory.mover.loot = nil
            end
            if memory.hunt_action == "loot" then
                context.game.player.pickup(false)
            elseif memory.hunt_action == "combat" then
                cancel_combat()
                context.game.player.skill(nil)
            end
            memory.hunt_action, memory.hunt_drop = action, nil
            if not perch then
                publish(world)
                return
            end
        end
        memory.hunt_action = action
        local mover = ensure_mover()
        if mover then
            local status, reason
            if action == "combat" then
                status, reason = combat.step(context, world, mob, mover, {perch = perch})
                if status ~= "failed" then heat_target_id = mob.object_id end
            elseif action == "loot" then
                memory.hunt_drop = drop
                status, reason = loot_step(drop, mover)
                if status ~= "running" then memory.hunt_drop = nil end
            else
                status, reason = hunt.step(context, world, memory.graph, mover)
            end
            if status == "failed" then
                if action == "combat" then metric_call("target", nil) end
                if reason == "no_progress" then
                    metric_call("event", "stuck", {map_id = world.map_id, platform = character.platform, unattributed = true})
                end
                bot.last_error = reason
                if action == "combat" then
                    local edge = mover.status == "failed" and mover.edges and mover.edges[mover.index or 1]
                    if edge then
                        memory.hunt_failures = (memory.hunt_failures or 0) + 1
                        local portal_failure = edge.kind == "portal"
                        local structural = reason == "no_path" or reason == "unsupported_edge"
                            or reason == "invalid_edge" or reason == "character_unavailable" or portal_failure
                        if structural and edge.from and edge.to and edge.from ~= edge.to then
                            memory.blocked = memory.blocked or {}
                            local key = string.format("%d:%d", edge.from, edge.to)
                            if portal_failure then key = key .. ":portal" end
                            memory.blocked[key] = true
                        end
                    end
                    if reason == "retreat_blocked" or reason == "timeout" or reason == "no_progress"
                        or reason == "landing_mismatch" then
                        memory.hunt_action, memory.hunt_patrol, memory.hunt_idle = nil, nil, nil
                        memory.hunt_failures = 0
                    end
                    if not memory.hunt_error_at or now - memory.hunt_error_at >= 10 then
                        io_module.event(context, "error", {reason = reason, edge_kind = edge and edge.kind,
                            edge_from = edge and edge.from, edge_to = edge and edge.to, edge_x = edge and edge.x})
                        memory.hunt_error_at = now
                    end
                end
            end
        end
        publish(world)
        return
    end
    if terrain_ready then
        local skip_movement = false
        if bot.mode == "follow" then
            mark("follow")
            if memory.follow_blocked_generation ~= generation then
                memory.follow_blocked_generation, memory.follow_blocked = generation, {}
                memory.follow_unreachable, memory.follow_unreachable_event_at = nil, nil
                memory.follow_air_since, memory.follow_air_reason = nil, nil
            end
            -- A character already on a rope is not a valid grounded planner start.
            -- Do not disturb an edge that this mover itself is executing.
            local action, follow_error = follow.update(context, world)
            local current_edge = memory.mover and memory.mover.edges
                and memory.mover.edges[memory.mover.index or 1]
            local rope_active = memory.mover and memory.mover.status == "running" and memory.path_target
                and memory.path_target.scene_generation == generation and current_edge
                and (current_edge.kind == "rope" or current_edge.kind == "rope_grab"
                    or current_edge.kind == "rope_climb" or current_edge.kind == "rope_leave"
                    or current_edge.kind == "rope_hop")
                and (character.on_ground == false or memory.mover.on_rope == true)
            -- Do not replace or stop a rope edge while attached or airborne.
            -- Re-evaluate the moving target after the edge safely completes.
            if rope_active then action, follow_error = nil, nil end
            if memory.follow_rope_exit and (not action or action.kind ~= "move") then
                context.game.player.move(nil); context.game.player.jump(false)
                memory.follow_rope_exit = nil
            end
            local active = memory.mover and memory.mover.status == "running" and memory.path_target
            local physics = context.game.character and context.game.character.physics
            local vertical = physics and physics.velocity and physics.velocity.y
            local unknown_falling = character.on_ground == nil and type(vertical) == "number"
                and math.abs(vertical) > 10
            local unknown_rope = character.on_ground == nil and physics and vertical == nil
            if action and action.kind == "move"
                and (character.on_ground == false or unknown_falling or unknown_rope) and not active then
                local p = context.game.player
                local exit = memory.follow_rope_exit
                if not exit then
                    if memory.mover then move.stop(memory.mover) else p.move(nil) end
                    local physics = context.game.character and context.game.character.physics
                    local velocity = physics and physics.velocity
                    local rope
                    if character.on_ground ~= true and physics and (not velocity or velocity.y == nil) then
                        for _, candidate in ipairs(memory.graph.ropes or {}) do
                            if math.abs(character.x - candidate.x) <= 10
                                and character.y >= math.min(candidate.y1, candidate.y2)
                                and character.y <= math.max(candidate.y1, candidate.y2) then rope = candidate; break end
                        end
                    end
                    exit = {phase=rope and "observe" or "wait", started=now, x=character.x, y=character.y, rope=rope}
                    memory.follow_rope_exit = exit
                end
                if exit.phase == "observe" then
                    if math.abs(character.x - exit.x) > 1 or math.abs(character.y - exit.y) > 1 then
                        exit.phase = "wait"
                    elseif now - exit.started >= 0.15 then
                        exit.phase, exit.progress_time, exit.y = "down", now, character.y
                    end
                end
                if exit.phase == "down" then
                    local physics = context.game.character and context.game.character.physics
                    if physics and physics.velocity and type(physics.velocity.y) == "number" then
                        p.move(nil)
                        exit.phase = "fall"
                    end
                end
                if exit.phase == "fall" and now - exit.started >= 6 then exit.phase = "failed" end
                if exit.phase == "down" then
                    if character.y - exit.y >= 3 then exit.progress_time, exit.y = now, character.y end
                    if now - exit.started >= 6 then
                        exit.phase = "failed"
                    elseif now - exit.progress_time >= 1 then
                        -- Jump only towards a nearby, geometrically supported landing strip.
                        local best, distance
                        for _, platform in ipairs(memory.graph.platforms or {}) do
                            local margin = math.min(8, (platform.right - platform.left) / 4)
                            local x = math.max(platform.left + margin, math.min(platform.right - margin, character.x))
                            local dx = math.abs(x - character.x)
                            local y = terrain.platform_at(memory.graph, x, character.y + 20, 20)
                            if dx > 8 and dx <= 30 and y and memory.graph.platforms[y] == platform then
                                local clear = true
                                for i = 1, #(memory.graph.walls or {}), 3 do
                                    local wx, top, bottom = memory.graph.walls[i], memory.graph.walls[i+1], memory.graph.walls[i+2]
                                    if wx > math.min(x, character.x) and wx < math.max(x, character.x)
                                        and top <= character.y + 40 and bottom >= character.y - 20 then clear = false end
                                end
                                for _, obstacle in ipairs(memory.graph.platforms or {}) do
                                    if obstacle ~= platform then
                                        for i = 1, #obstacle.segments, 4 do
                                            local left, right = obstacle.segments[i], obstacle.segments[i+1]
                                            local y1, y2 = obstacle.segments[i+2], obstacle.segments[i+3]
                                            if right >= math.min(x, character.x) and left <= math.max(x, character.x)
                                                and math.min(y1, y2) <= character.y + 40
                                                and math.max(y1, y2) >= character.y - 20 then clear = false end
                                        end
                                    end
                                end
                                if clear and (not distance or dx < distance) then best, distance = x, dx end
                            end
                        end
                        if best then
                            exit.direction = best < character.x and "left" or "right"
                            exit.phase = "prepare_jump"
                        else
                            exit.phase = "failed"
                        end
                    else
                        if not p.move("down") then exit.phase = "failed" end
                    end
                end
                if exit.phase == "prepare_jump" then
                    p.move(nil, "y")
                    if p.move(exit.direction) then exit.phase, exit.jump_time = "jump", now else exit.phase = "failed" end
                elseif exit.phase == "jump" then
                    if p.move(exit.direction) and p.jump() then exit.phase, exit.jump_time = "flight", now
                    else exit.phase = "failed" end
                elseif exit.phase == "flight" then
                    if now - exit.jump_time >= 0.3 then p.jump(false) end
                    if now - exit.started >= 6 then exit.phase = "failed" end
                end
                if exit.phase == "failed" then p.move(nil); p.jump(false) end
                local reason = (exit.phase == "failed" or (exit.phase == "wait" and now - exit.started >= 2))
                    and "follow_ground_timeout" or "character_not_grounded"
                if memory.follow_air_reason ~= reason then
                    io_module.event(context, "follow/wait", {reason = reason, scene_generation = generation})
                    memory.follow_air_reason = reason
                end
                bot.last_error = reason
                publish(world)
                return
            end
            if character.on_ground == true then
                if memory.follow_rope_exit then
                    context.game.player.move(nil); context.game.player.jump(false)
                    memory.follow_rope_exit = nil
                end
                memory.follow_air_since, memory.follow_air_reason = nil, nil
            end
            if action and action.kind == "move" then
                local from = world.character and world.character.platform
                local to = terrain.platform_at(memory.graph, action.x, action.y, tolerance)
                if from and to then
                    local path_target = memory.path_target
                    local target_moved = true
                    if memory.mover and memory.mover.status == "running" and path_target and path_target.platform == to
                        and path_target.scene_generation == generation
                        and path_target.x ~= nil and path_target.y ~= nil then
                        local dx, dy = action.x - path_target.x, action.y - path_target.y
                        local stop_distance = action.stop_distance or (bot.config or defaults).stop_distance
                            or defaults.stop_distance
                        target_moved = dx * dx + dy * dy >= stop_distance * stop_distance
                    end
                    if target_moved then
                        local character_data = context.game.character
                        local movement = character_data and character_data.movement or {}
                        local model = type(movement.model) == "table" and movement.model
                            or movement.defaults or movement.model_defaults or {}
                        local speed = movement.max_speed or model.max_speed
                        local max_jump_height = movement.max_jump_height or model.max_jump_height
                        if speed == nil or max_jump_height == nil then
                            bot.last_error = "movement_unavailable"
                            if memory.mover then move.stop(memory.mover) end
                            memory.path_target = nil
                            skip_movement = true
                        elseif not ensure_mover() then
                            memory.path_target = nil
                            skip_movement = true
                        else
                            local blocked = {}
                            for key, value in pairs(memory.blocked or {}) do blocked[key] = value end
                            for key, value in pairs(memory.follow_blocked) do blocked[key] = value end
                            local edges, plan_error = terrain.plan(memory.graph, from, to, {
                                speed = speed, max_jump_height = max_jump_height, blocked = blocked,
                            })
                            if edges and #edges == 0 and from == to and type(action.x) == "number" then
                                local character = world.character or {}
                                if type(character.x) == "number" then
                                    edges = {{
                                        kind = "walk", from = from, to = to,
                                        x = character.x, destination = action.x, rise = 0,
                                    }}
                                end
                            end
                            if from ~= to and (plan_error == "no_path" or (edges and #edges == 0)) then
                                memory.follow_unreachable = {from = from, to = to}
                                bot.last_error = "no_path"
                                io_module.event(context, "follow/wait", {reason = "no_path", from = from, to = to,
                                    scene_generation = generation, attempted_edges = memory.follow_blocked})
                                action = follow.update(context, world)
                            elseif edges then
                                local set, set_error = move.set_path(memory.mover, edges)
                                if set then
                                    memory.path_target = {
                                        platform = to, scene_generation = generation, x = action.x, y = action.y,
                                    }
                                else
                                    bot.last_error = set_error or "set_path_failed"
                                    move.stop(memory.mover)
                                    memory.path_target = nil
                                end
                            else
                                bot.last_error = plan_error or "path_plan_failed"
                                move.stop(memory.mover)
                                memory.path_target = nil
                            end
                        end
                    end
                else
                    if memory.mover then move.stop(memory.mover) end
                    context.game.player.move(nil)
                    context.game.player.jump(false)
                    context.game.player.skill(nil)
                    memory.path_target = nil
                    skip_movement = true
                end
            elseif follow_error and follow_error ~= "not_implemented" then
                bot.last_error = follow_error
            end
            if action and action.kind == "wait" then
                if memory.mover then move.stop(memory.mover) end
                memory.path_target = nil
                skip_movement = true
            end
        end

        local movement_status
        if not skip_movement and memory.mover and bot.mode == "follow" then
            local movement_error
            movement_status, movement_error = move.step(memory.mover, context, world)
            if movement_status == "failed" and movement_error and movement_error ~= "not_implemented" then
                local edge = memory.mover.edges and memory.mover.edges[memory.mover.index or 1]
                if edge and type(edge.from) == "number" and type(edge.to) == "number" and type(edge.kind) == "string" then
                    local key = string.format("%d:%d:%s", edge.from, edge.to, edge.kind)
                    memory.follow_blocked[key] = true
                elseif memory.path_target and character.platform then
                    memory.follow_unreachable = {from = character.platform, to = memory.path_target.platform}
                    io_module.event(context, "follow/wait", {reason = "no_path", from = character.platform,
                        to = memory.path_target.platform, scene_generation = generation,
                        attempted_edges = memory.follow_blocked})
                end
                bot.last_error = movement_error
                local physics = context.game.character and context.game.character.physics
                local velocity = physics and physics.velocity
                io_module.event(context, "error", {reason = movement_error, edge = edge})
                if memory.follow_diagnostic_generation ~= generation or not memory.follow_diagnostic_at
                    or now - memory.follow_diagnostic_at >= 10 then
                    io_module.event(context, "follow/move_failure", {reason = movement_error,
                        edge_from = edge and edge.from, edge_to = edge and edge.to,
                        edge_kind = edge and edge.kind, edge_x = edge and edge.x,
                        edge_destination = edge and edge.destination, rope_index = edge and edge.rope_index,
                        shortcut_id = edge and edge.shortcut_id,
                        phase = memory.mover.phase, edge_index = memory.mover.index,
                        x = character.x, y = character.y, platform = character.platform, on_ground = character.on_ground,
                        velocity_x = velocity and velocity.x, velocity_y = velocity and velocity.y,
                        scene_generation = generation})
                    memory.follow_diagnostic_generation, memory.follow_diagnostic_at = generation, now
                end
                move.stop(memory.mover)
                memory.path_target = nil
            end
        end

    end

    publish(world)
end
