-- 成长事务的一般意图门禁（T4.2b）：equipment/ap/sp 在共享事实授权（主控 growth
-- admission 窗口）之后，还要申请 normal 排他动作槽租约；收到主控 decision.grant
-- 的下一 tick 才提交最终事务（换装、AP/SP 加点），避免与行为会话争用同一动作槽。
--
-- 一个会话同一时刻只有一条租约：request_id 由 worker、admission window 和会话 ID
-- 生成；窗口变化即先交回旧租约再换新 id、清掉旧授权。持有期间默认每 1s 重发同一
-- request_id 续租，主控按租约续期、不重复 grant。窗口结束/撤销/禁用、交接 retiring
-- 或 resolution 完成后 want=false，由 spec.tick 交回租约；被 preempt/yield 时清授权
-- 并释放本会话输入。
--
-- 授权等待 5 秒超时（本会话错过 decision.grant）时撤回旧租约、递增 epoch 换新
-- request_id 重新申请并记 growth/arbiter_recover，避免“持有租约但不提交事务”的
-- 无人值守卡死。
--
-- 回退：Runtime 无 context.events 或角色 config.conf 的 growth_arbiter=0 时完全不发
-- 意图、不等待授权，spec.tick 直接运行原入口逻辑。开关按会话缓存一次，运行中修改
-- config.conf 需要重启 Bot 才生效。
local io_module = require("lib.io")
local plugin = require("lib.plugin")
local M = {}

local PLUGIN_PREFIX = "growth:"
local INTENT = "growth"
local INTENT_TTL_MS = 10000
local INTENT_INTERVAL_MS = 1000
local GRANT_WAIT_SECONDS = 5
local SCORE = 0.9
local MAX_ID_BYTES = 128
local MAX_PART_BYTES = 64

local function part(value)
    local text = tostring(value or ""):gsub("[^%w_.:%-]", "_")
    if #text > MAX_PART_BYTES then text = text:sub(1, MAX_PART_BYTES) end
    return text
end

-- 稳定租约 id：同一 worker/window/session/epoch 每 tick 生成同一个值，主控据此识别
-- 续租；window 或 epoch 变化自然换 id。epoch 只在错失授权等恢复场景递增，用于换一条
-- 全新租约。
function M.request_id(worker, window, script_id, epoch)
    local id = PLUGIN_PREFIX .. part(worker) .. ":" .. part(window) .. ":" .. part(script_id)
    if type(epoch) == "number" and epoch > 0 then id = id .. ":" .. part(epoch) end
    if #id > MAX_ID_BYTES then id = id:sub(1, MAX_ID_BYTES) end
    return id
end

local function config_enabled(context, session)
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" or type(api.poll) ~= "function" then
        return false
    end
    session.bot_root = session.bot_root or "/work/bot"
    local enabled = true
    local file = io.open(session.bot_root .. "/config.conf", "r")
    if file then
        for line in file:lines() do
            local key, value = line:match("^([%w_]+)=(.*)$")
            if key == "growth_arbiter" then enabled = value ~= "0" end
        end
        file:close()
    end
    return enabled
end

local function ensure_state(context)
    local session = context.state
    local arbiter = session.growth_arbiter
    if type(arbiter) ~= "table" then
        arbiter = {granted = false, want = false}
        session.growth_arbiter = arbiter
    end
    if arbiter.enabled == nil then arbiter.enabled = config_enabled(context, session) end
    return arbiter
end

local function release_input(context)
    local player = context.game and context.game.player
    if type(player) == "table" and type(player.stop) == "function" then
        pcall(player.stop, "owned")
    end
end

-- 在 growth_resident.main 算出有效 admission window 后调用，维护 want/request_id。
-- value 为 nil 表示当前没有有效窗口（结束/撤销/禁用/retiring/resolution 完成）。
-- 窗口切换时先交回旧租约再换新 id：排他窗口不能靠旧 TTL 阻塞后续申请；窗口结束
-- 时保留 request_id，交给 spec.tick 统一 release。
function M.window(context, worker, value)
    local arbiter = ensure_state(context)
    value = type(value) == "string" and value or nil
    if not arbiter.enabled then
        arbiter.want, arbiter.window = false, nil
        arbiter.request_id, arbiter.granted, arbiter.waiting_since = nil, false, nil
        return
    end
    local script_id = context.tick and context.tick.script_id
    if type(script_id) ~= "string" or script_id == "" then return end
    if value ~= arbiter.window then
        if arbiter.request_id and value ~= nil then
            plugin.release(context, arbiter.request_id)
            arbiter.request_id = nil
        end
        arbiter.window = value
        arbiter.granted, arbiter.waiting_since = false, nil
        arbiter.want = value ~= nil
    end
    if value == nil then return end
    if not arbiter.request_id then
        arbiter.request_id = M.request_id(worker, value, script_id, arbiter.epoch)
        arbiter.granted = false
    end
    -- 授权等待超时：裁决事件可能被本会话错过（例如连续 tick 超限 skip），同一
    -- request_id 的续租会一直维持主控侧排他窗口。撤回旧租约并换新 request_id
    -- 重新申请，避免“持有租约但不提交事务”无人值守卡死。
    if arbiter.granted then return end
    local now = tonumber(context.tick and context.tick.time) or 0
    arbiter.waiting_since = arbiter.waiting_since or now
    if now - arbiter.waiting_since < GRANT_WAIT_SECONDS then return end
    plugin.release(context, arbiter.request_id)
    arbiter.epoch = (arbiter.epoch or 0) + 1
    arbiter.request_id = M.request_id(worker, value, script_id, arbiter.epoch)
    arbiter.waiting_since = now
    pcall(io_module.event, context, "growth/arbiter_recover", {
        worker = worker,
        window = value,
        reason = "grant_wait_timeout",
        session_id = script_id,
    })
end

-- 是否仍在等待 decision.grant：门禁生效且当前窗口尚未授权。
function M.pending(context)
    local arbiter = ensure_state(context)
    return arbiter.enabled == true and arbiter.want == true and arbiter.granted ~= true
end

-- spec(worker, slots, run_tick) 返回 lib.plugin spec：run_tick 是原入口逻辑（含
-- growth_resident 的 admission 门禁），intents/决策回调只维护本会话的租约状态。
function M.spec(worker, slots, run_tick)
    local plugin_id = PLUGIN_PREFIX .. worker

    local function owns(value)
        return type(value) == "table" and value.plugin == plugin_id
            and type(value.request_id) == "string" and value.request_id ~= ""
    end

    -- 决策只认自己当前的 request_id；让行/抢占同时放开本会话提交的输入。
    local function drop_grant(context, value, stop_input)
        local arbiter = ensure_state(context)
        if not owns(value) or value.request_id ~= arbiter.request_id then return end
        arbiter.granted, arbiter.waiting_since = false, nil
        if stop_input then release_input(context) end
    end

    return {
        id = plugin_id,
        level = "normal",
        slots = slots,
        score = SCORE,
        exclusive = true,
        ttl_ms = INTENT_TTL_MS,
        intent_interval_ms = INTENT_INTERVAL_MS,
        intents = function(context)
            local arbiter = ensure_state(context)
            if not arbiter.enabled or not arbiter.want or not arbiter.request_id then return nil end
            -- 已授权也继续重发：同一 request_id 在主控侧是租约续期，不重复 grant。
            return {
                level = "normal",
                intent = INTENT,
                slots = slots,
                score = SCORE,
                ttl_ms = INTENT_TTL_MS,
                request_id = arbiter.request_id,
            }
        end,
        on_grant = function(context, value)
            local arbiter = ensure_state(context)
            if not owns(value) or value.request_id ~= arbiter.request_id then return end
            arbiter.granted, arbiter.waiting_since = true, nil
        end,
        on_yield = function(context, value)
            drop_grant(context, value, true)
        end,
        on_preempt = function(context, value)
            drop_grant(context, value, true)
        end,
        on_release = function(context, value)
            drop_grant(context, value, false)
        end,
        tick = function(context)
            local arbiter = ensure_state(context)
            -- Runtime 取 main 的前两个返回值作为 return_value/return_reason
            -- （如 retiring 的 "done","supply_handoff"），包装后原样透传。
            local result, reason = run_tick(context)
            if not arbiter.enabled then return result, reason end
            if not arbiter.want then
                -- 撤销/结束：停止申请并交回窗口（未授权的悬挂意图也一并撤回）。
                local request_id = arbiter.request_id
                arbiter.request_id, arbiter.granted, arbiter.waiting_since = nil, false, nil
                if request_id then plugin.release(context, request_id) end
            end
            return result, reason
        end,
    }
end

return M
