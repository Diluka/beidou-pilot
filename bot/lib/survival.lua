-- 生存侧车：10Hz 观察 HP/MP 与背包，按 0.2s 节奏复用 lib.sustain 用药。
--
-- T4.2b 起用药动作接入主控仲裁（紧急意图）：先发布 intent.urgent 申请 item
-- 槽，收到主控 decision.grant 后才提交 use_item(id)；释放类动作 use_item(nil)
-- 不受门禁，保证让行、死亡、观察缺失时能及时放开按键。角色配置
-- config.conf 的 survival_arbiter=0 可回退为直接提交的旧路径。
--
-- T4.2c 起 item 槽动作改由主控代理提交（动作单写者切片 1）：授权期间
-- use_item(id) 发布 action.request 请求主控在自己的会话执行；本会话不再直接
-- 调用 player.use_item。角色配置 action_proxy=0 可回退 T4.2b 的本地直提路径。
--
-- 无人值守要求主控缺席也要能自保：申请后 DEGRADE_SECONDS 内没有裁决，或已
-- 持有的授权超过 GRANT_TIMEOUT_SECONDS 没有续期/释放，自动降级为直接提交并
-- 记 survival/arbiter_degrade 事件；代理启用时另记 survival/action_proxy_degrade
-- （限频，transitional）。请求发布失败时立即切回本地直提并同样记录。需求解除
-- 后自动恢复仲裁/代理路径。
local action_client = require("lib.action_client")
local io_module = require("lib.io")
local plugin = require("lib.plugin")
local scheduler_module = require("lib.scheduler")
local signal = require("lib.survival_signal")
local sustain = require("lib.sustain")
local M = {}

local PLUGIN_ID = "survival"
local INTENT_INTERVAL_MS = 1000
local INTENT_TTL_MS = 5000
local DEGRADE_SECONDS = 5
local GRANT_TIMEOUT_SECONDS = 6
local PROXY_DEGRADE_LOG_INTERVAL = 10
local ACTION_REJECT_LOG_INTERVAL = 10
local ACTION_RESULT_TIMEOUT = 2

local function now_of(context)
    local time = context.tick and context.tick.time
    return type(time) == "number" and time or 0
end

local function ensure_state(context)
    local state = context.state
    local arbiter = state.survival_arbiter
    if not arbiter then
        arbiter = {want = false, granted = false, degraded = false, item_requested = false}
        state.survival_arbiter = arbiter
    end
    return arbiter
end

local function log_event(context, topic, payload)
    pcall(io_module.event, context, topic, payload)
end

-- 同类事件限频写入 events.jsonl：结果被拒或降级过渡期不允许逐 tick 刷屏。
local function log_limited(context, state, key, topic, payload, interval)
    local now = now_of(context)
    if state[key] and now - state[key] < interval then return false end
    state[key] = now
    log_event(context, topic, payload)
    return true
end

-- 事件总线存在时才可能启用仲裁与动作代理；两个开关独立读 config.conf，
-- 缺省都启用。配置按会话缓存一次：运行中改 config.conf 需要重启 Bot 才生效。
local function session_config(context, state)
    if state.survival_config then return state.survival_config end
    local config = {arbiter = false, proxy = false}
    local api = context.events
    if type(api) == "table" and type(api.publish) == "function" and type(api.poll) == "function" then
        config.arbiter = true
        config.proxy = true
        local file = io.open((state.bot_root or "/work/bot") .. "/config.conf", "r")
        if file then
            for line in file:lines() do
                local key, value = line:match("^([%w_]+)=(.*)$")
                if key == "survival_arbiter" then config.arbiter = value ~= "0" end
                if key == "action_proxy" then config.proxy = value ~= "0" end
            end
            file:close()
        end
    end
    state.survival_config = config
    return config
end

local function reset_grant(arbiter)
    arbiter.granted = false
    arbiter.grant_request = nil
    arbiter.granted_at = nil
    arbiter.want = false
    arbiter.want_at = nil
end

-- 代理降级：下一 tick 起 action_player=nil，回到本地直接提交；事件限频，
-- 只记录一次过渡（transitional）。
local function degrade_proxy(context, arbiter, reason)
    arbiter.degraded = true
    log_limited(context, context.state, "action_proxy_degrade_at", "survival/action_proxy_degrade", {
        reason = reason,
        session_id = context.tick and context.tick.script_id,
    }, PROXY_DEGRADE_LOG_INTERVAL)
end

-- 降级/让行前尽力撤回主控会话里的物品意图：release_item 是安全放槽，
-- 不要求租约。发布失败时无法跨会话撤回，只能靠本地兜底并记录降级。
local function release_proxy_item(context, arbiter, lease, reason)
    if not arbiter.proxy_enabled or not arbiter.item_requested then return true end
    arbiter.item_requested = false
    arbiter.pending_action = nil
    local request_id, error_reason = action_client.request(context, PLUGIN_ID, "item", "release_item", {
        lease = lease or "",
        reason = reason,
    })
    if request_id then return true end
    degrade_proxy(context, arbiter, "publish_failed:" .. tostring(error_reason))
    return false
end

-- 释放 item 槽：代理启用且确实发过用药请求时走 action.request；代理关闭或
-- 尚未发过请求时不产生多余请求，也绝不本地提交。
local function release_item_slot(context, arbiter)
    if arbiter.proxy_enabled then
        release_proxy_item(context, arbiter, arbiter.grant_request, "preempt")
        return
    end
    local player = context.game and context.game.player
    if type(player) == "table" and type(player.use_item) == "function" then
        pcall(player.use_item, nil)
    end
end

local function owns_decision(value)
    return type(value) == "table" and value.plugin == PLUGIN_ID
end

-- 门禁后的 player 代理：只有“消耗药品”需要授权；nil 是释放槽位。
-- 代理启用时 granted 的消耗与释放都发布 action.request，本会话不直接提交。
local function gated_player(context, arbiter)
    local player = context.game.player
    local proxy = arbiter.proxy_enabled
    return {
        use_item = function(id)
            if id == nil then
                if not proxy then return player.use_item(nil) end
                if not arbiter.item_requested then return true end
                if release_proxy_item(context, arbiter, arbiter.grant_request, "release") then
                    return true
                end
                return player.use_item(nil)
            end
            if not arbiter.granted then
                arbiter.blocked = true
                return nil, "arbiter_not_granted"
            end
            if not proxy then return player.use_item(id) end
            local request_id, reason = action_client.request(context, PLUGIN_ID, "item", "use_item", {
                lease = arbiter.grant_request,
                item = id,
                reason = "sustain",
            })
            if request_id then
                arbiter.item_requested = true
                arbiter.pending_action = {request_id = request_id, at = now_of(context), op = "use_item"}
                return true
            end
            -- 发布失败：主控收不到请求，立即切回本地直提保证自保，并记录降级。
            degrade_proxy(context, arbiter, "publish_failed:" .. tostring(reason))
            return player.use_item(id)
        end,
    }
end

local function disposition(context, world, action_player)
    local handled, reason, action_owned = sustain.step(context, world, action_player)
    return {
        status = handled and "protecting" or "waiting",
        block_dynamic = false,
        reason = reason,
        action_owned = action_owned == true,
    }
end

local function tick_impl(context, action_player)
    local state = context.state
    state.bot_root = state.bot_root or "/work/bot"
    state.survival_scheduler = state.survival_scheduler or scheduler_module.new()
    local now = context.tick.time
    local character = context.game.character
    local inventory = context.game.inventory
    local observed = {
        now = now,
        character = character and {
            hp = character.hp,
            max_hp = character.max_hp,
            mp = character.mp,
            max_mp = character.max_mp,
        } or nil,
        inventory = inventory and inventory.status == "ok" and inventory.items or nil,
    }
    local unsafe = not observed.character or observed.character.hp == nil or observed.character.hp == 0
        or observed.character.max_hp == nil or observed.character.max_hp <= 0 or observed.character.mp == nil
        or observed.character.max_mp == nil or observed.character.max_mp <= 0 or not observed.inventory
    local slot = state.survival_scheduler.slots.sustain
    if unsafe and slot then slot.next_run_at = nil end
    local result, ran = scheduler_module.run(state.survival_scheduler, "sustain", now, 0.2, 0.2, function()
        local world = context.game.world
        local map_id = world and world.ready == true and world.map_id or nil
        local handed_off, handoff_error = signal.consume(state.bot_root, context.tick.script_id, map_id)
        if handed_off then
            context.game.player.stop("owned")
            return {status = "done", reason = "supply_handoff"}
        end
        if handoff_error then
            if state.handoff_error ~= handoff_error or not state.handoff_error_at
                or now - state.handoff_error_at >= 10 then
                state.handoff_error, state.handoff_error_at = handoff_error, now
                context.game.log("survival/handoff: " .. tostring(handoff_error))
            end
        else
            state.handoff_error, state.handoff_error_at = nil, nil
        end
        return disposition(context, observed, action_player)
    end)
    if result.status == "done" then return "done", result.reason end
    if result.reason and ran then return result.status, result.reason end
    return result.status
end

-- 每 tick 收尾：维护 want/granted/degraded 状态机。
-- want 只在“确实有一次消耗药品被门禁拦下”后置位，避免无药时也占住紧急窗口；
-- granted 在需求解除后主动 intent.release，不等仲裁 TTL。
local function after_tick(context)
    local state = context.state
    local arbiter = state.survival_arbiter
    local now = now_of(context)
    local sustain_state = state.sustain
    local need = type(sustain_state) == "table"
        and (sustain_state.need_hp == true or sustain_state.need_mp == true)
    local degrade_payload = {
        session_id = context.tick and context.tick.script_id,
    }
    -- 代理模式的结果看门狗：请求发出后 2 秒没有 action.result，说明主控缺席或执行器
    -- 未接线；切回本地直提自保（transitional），恢复后再回代理。
    if arbiter.proxy_enabled and arbiter.pending_action and arbiter.pending_action.at
        and now - arbiter.pending_action.at >= ACTION_RESULT_TIMEOUT then
        arbiter.pending_action = nil
        degrade_proxy(context, arbiter, "result_timeout")
    end
    if arbiter.blocked then
        arbiter.want = true
        arbiter.want_at = arbiter.want_at or now
    elseif not need then
        arbiter.want = false
        arbiter.want_at = nil
    end
    arbiter.blocked = false
    if arbiter.granted and not need and arbiter.grant_request then
        if plugin.release(context, arbiter.grant_request) then
            arbiter.granted, arbiter.grant_request, arbiter.granted_at = false, nil, nil
        end
    end
    if arbiter.granted and arbiter.granted_at and now - arbiter.granted_at > GRANT_TIMEOUT_SECONDS then
        local lease = arbiter.grant_request
        reset_grant(arbiter)
        arbiter.degraded = true
        degrade_payload.reason = "grant_timeout"
        log_event(context, "survival/arbiter_degrade", degrade_payload)
        if arbiter.proxy_enabled then
            release_proxy_item(context, arbiter, lease, "degrade")
            log_limited(context, state, "action_proxy_degrade_at", "survival/action_proxy_degrade",
                degrade_payload, PROXY_DEGRADE_LOG_INTERVAL)
        end
    end
    if arbiter.want and not arbiter.granted and not arbiter.degraded and arbiter.want_at
        and now - arbiter.want_at >= DEGRADE_SECONDS then
        arbiter.degraded = true
        degrade_payload.reason = "grant_unavailable"
        degrade_payload.waited = now - arbiter.want_at
        log_event(context, "survival/arbiter_degrade", degrade_payload)
        if arbiter.proxy_enabled then
            log_limited(context, state, "action_proxy_degrade_at", "survival/action_proxy_degrade",
                degrade_payload, PROXY_DEGRADE_LOG_INTERVAL)
        end
    end
    if arbiter.degraded and not need and not arbiter.want then arbiter.degraded = false end
end

-- 动作结果只做审计与失败日志：不改变门禁/租约状态机，也不阻塞后续动作。
local function on_action_result(context, value)
    if not owns_decision(value) then return end
    local arbiter = ensure_state(context)
    local pending = arbiter.pending_action
    if pending and type(value.request_id) == "string" and pending.request_id == value.request_id then
        arbiter.pending_action = nil
        if value.accepted ~= true then arbiter.item_requested = false end
    end
    arbiter.last_action_result = {
        request_id = value.request_id,
        accepted = value.accepted == true,
        reason = value.reason,
        at = now_of(context),
    }
    if value.accepted ~= false then return end
    log_limited(context, context.state, "action_reject_log_at", "survival/action_rejected", {
        plugin = value.plugin,
        request_id = value.request_id,
        slot = type(value.slot) == "string" and value.slot or nil,
        op = type(value.op) == "string" and value.op or nil,
        reason = type(value.reason) == "string" and value.reason or nil,
        session_id = context.tick and context.tick.script_id,
    }, ACTION_REJECT_LOG_INTERVAL)
end

local spec = {
    id = PLUGIN_ID,
    level = "urgent",
    events = {"action.result"},
    -- 紧急用药只占 item 槽：与一般持有者的 move/skill/pickup 槽可共存。
    slots = {"item"},
    intent_interval_ms = INTENT_INTERVAL_MS,
    ttl_ms = INTENT_TTL_MS,
    intents = function(context)
        local arbiter = context.state.survival_arbiter
        if not arbiter or not arbiter.want or arbiter.degraded then return nil end
        if arbiter.granted then
            -- 只有代理模式需要跨 5s TTL 维持租约：用同一 request_id 续租让主控刷新 urgent
            -- 窗口 TTL、不重复 grant，避免动作代理的 lease_invalid 抖动；需求解除后主动
            -- release。本地直提回退路径保持 T4.2b 语义（不续租，靠 grant 超时降级）。
            if not arbiter.proxy_enabled or not arbiter.grant_request then return nil end
            -- 代理模式无法从裁决事件观察续期，用本会话的续租发布作为活性时间；
            -- 主控真实缺席由 after_tick 的 action.result 看门狗兜底。
            arbiter.granted_at = now_of(context)
            return {level = "urgent", intent = "sustain", score = 100, request_id = arbiter.grant_request}
        end
        return {level = "urgent", intent = "sustain", score = 100}
    end,
    on_grant = function(context, value)
        if not owns_decision(value) then return end
        local arbiter = ensure_state(context)
        arbiter.granted = true
        arbiter.grant_request = value.request_id
        arbiter.granted_at = now_of(context)
    end,
    on_release = function(context, value)
        if not owns_decision(value) then return end
        reset_grant(ensure_state(context))
    end,
    on_yield = function(context, value)
        if not owns_decision(value) then return end
        reset_grant(ensure_state(context))
    end,
    on_preempt = function(context, value)
        if not owns_decision(value) then return end
        local arbiter = ensure_state(context)
        reset_grant(arbiter)
        release_item_slot(context, arbiter)
    end,
    on_action_result = on_action_result,
    tick = function(context)
        local arbiter = context.state.survival_arbiter
        return tick_impl(context, arbiter and arbiter.action_player)
    end,
}

function M.step(context)
    local state = context.state
    state.bot_root = state.bot_root or "/work/bot"
    local arbiter = ensure_state(context)
    local config = session_config(context, state)
    if not config.arbiter then
        return tick_impl(context, nil)
    end
    arbiter.proxy_enabled = config.proxy
    arbiter.blocked = false
    arbiter.action_player = nil
    if not arbiter.degraded then
        arbiter.action_player = gated_player(context, arbiter)
    end
    local ok, status, reason = pcall(plugin.run, context, spec)
    if not ok then
        -- 仲裁协议自身出错时优先自保：降级为直接提交并记录原因，等需求解除后恢复。
        arbiter.degraded = true
        arbiter.action_player = nil
        log_event(context, "survival/arbiter_error", {
            reason = tostring(status),
            session_id = context.tick and context.tick.script_id,
        })
        if arbiter.proxy_enabled then
            release_proxy_item(context, arbiter, arbiter.grant_request, "degrade")
        end
        return tick_impl(context, nil)
    end
    after_tick(context)
    return status, reason
end

return M
