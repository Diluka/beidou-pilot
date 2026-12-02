-- 生存侧车：10Hz 观察 HP/MP 与背包，按 0.2s 节奏复用 lib.sustain 用药。
--
-- T4.2b 起用药动作接入主控仲裁（紧急意图）：先发布 intent.urgent 申请 item
-- 槽，收到主控 decision.grant 后才提交 use_item(id)；释放类动作 use_item(nil)
-- 不受门禁，保证让行、死亡、观察缺失时能及时放开按键。角色配置
-- config.conf 的 survival_arbiter=0 可回退为直接提交的旧路径。
--
-- 无人值守要求主控缺席也要能自保：申请后 DEGRADE_SECONDS 内没有裁决，或已
-- 持有的授权超过 GRANT_TIMEOUT_SECONDS 没有续期/释放，自动降级为直接提交并
-- 记 survival/arbiter_degrade 事件；需求解除后自动恢复仲裁路径。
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

local function now_of(context)
    local time = context.tick and context.tick.time
    return type(time) == "number" and time or 0
end

local function ensure_state(context)
    local state = context.state
    local arbiter = state.survival_arbiter
    if not arbiter then
        arbiter = {want = false, granted = false, degraded = false}
        state.survival_arbiter = arbiter
    end
    return arbiter
end

local function log_event(context, topic, payload)
    pcall(io_module.event, context, topic, payload)
end

-- 仅在 Runtime 提供跨会话事件总线时启用仲裁；旧镜像/离线路径自动走旧行为。
-- 配置按会话缓存一次：运行中改 config.conf 需要重启 Bot 才生效。
local function arbitration_enabled(context, state)
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" or type(api.poll) ~= "function" then
        return false
    end
    if state.survival_arbiter_config == nil then
        local enabled = true
        local file = io.open((state.bot_root or "/work/bot") .. "/config.conf", "r")
        if file then
            for line in file:lines() do
                local key, value = line:match("^([%w_]+)=(.*)$")
                if key == "survival_arbiter" then enabled = value ~= "0" end
            end
            file:close()
        end
        state.survival_arbiter_config = {enabled = enabled}
    end
    return state.survival_arbiter_config.enabled
end

local function reset_grant(arbiter)
    arbiter.granted = false
    arbiter.grant_request = nil
    arbiter.granted_at = nil
    arbiter.want = false
    arbiter.want_at = nil
end

local function release_item_slot(context)
    local player = context.game and context.game.player
    if type(player) == "table" and type(player.use_item) == "function" then
        pcall(player.use_item, nil)
    end
end

local function owns_decision(value)
    return type(value) == "table" and value.plugin == PLUGIN_ID
end

-- 只有“消耗药品”需要授权；nil 是释放槽位，任何状态下都直接提交。
local function gated_player(context, arbiter)
    local player = context.game.player
    return {
        use_item = function(id)
            if id == nil then return player.use_item(nil) end
            if arbiter.granted then return player.use_item(id) end
            arbiter.blocked = true
            return nil, "arbiter_not_granted"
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
        reset_grant(arbiter)
        arbiter.degraded = true
        log_event(context, "survival/arbiter_degrade", {
            reason = "grant_timeout",
            session_id = context.tick and context.tick.script_id,
        })
    end
    if arbiter.want and not arbiter.granted and not arbiter.degraded and arbiter.want_at
        and now - arbiter.want_at >= DEGRADE_SECONDS then
        arbiter.degraded = true
        log_event(context, "survival/arbiter_degrade", {
            reason = "grant_unavailable",
            waited = now - arbiter.want_at,
            session_id = context.tick and context.tick.script_id,
        })
    end
    if arbiter.degraded and not need and not arbiter.want then arbiter.degraded = false end
end

local spec = {
    id = PLUGIN_ID,
    level = "urgent",
    -- 紧急用药只占 item 槽：与一般持有者的 move/skill/pickup 槽可共存。
    slots = {"item"},
    intent_interval_ms = INTENT_INTERVAL_MS,
    ttl_ms = INTENT_TTL_MS,
    intents = function(context)
        local arbiter = context.state.survival_arbiter
        if not arbiter or not arbiter.want or arbiter.granted or arbiter.degraded then return nil end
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
        reset_grant(ensure_state(context))
        release_item_slot(context)
    end,
    tick = function(context)
        local arbiter = context.state.survival_arbiter
        return tick_impl(context, arbiter and arbiter.action_player)
    end,
}

function M.step(context)
    local state = context.state
    state.bot_root = state.bot_root or "/work/bot"
    local arbiter = ensure_state(context)
    if not arbitration_enabled(context, state) then
        return tick_impl(context, nil)
    end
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
        return tick_impl(context, nil)
    end
    after_tick(context)
    return status, reason
end

return M
