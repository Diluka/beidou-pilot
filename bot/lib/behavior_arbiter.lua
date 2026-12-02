-- 行为会话的一般意图门禁（T4.2b）：idle/navigate/follow/hunt 在共享事实授权后
-- 先申请 normal 动作槽租约，收到主控 decision.grant 的下一 tick 才提交动作。
--
-- 一个行为会话同一时刻只有一条租约：request_id 由 kind、目标 generation 和
-- 会话 ID 生成，generation 变化即换 id 并清掉旧授权；持有期间默认每 1s 重发
-- 同一 request_id 续租，主控按租约续期、不重复 grant。目标撤销或行为结束
-- （active 不为 true）时发 intent.release 交回窗口；被 preempt/yield 时清授权
-- 并释放本会话输入。
--
-- 回退：Runtime 无 context.events 或角色 config.conf 的 behavior_arbiter=0 时
-- 完全不发意图、不等待授权，spec.tick 直接运行原入口逻辑。开关按会话缓存一次，
-- 运行中改 config.conf 需要重启 Bot 才生效。
local io_module = require("lib.io")
local plugin = require("lib.plugin")
local M = {}

local PLUGIN_PREFIX = "behavior:"
local INTENT_TTL_MS = 60000
local INTENT_INTERVAL_MS = 1000
local GRANT_WAIT_SECONDS = 5
local MAX_ID_BYTES = 128
local MAX_PART_BYTES = 64

local function part(value)
    local text = tostring(value or ""):gsub("[^%w_.:%-]", "_")
    if #text > MAX_PART_BYTES then text = text:sub(1, MAX_PART_BYTES) end
    return text
end

-- 稳定租约 id：同一 kind/generation/session/epoch 每 tick 生成同一个值，主控
-- 据此识别续租；generation 或 epoch 变化自然换 id，旧窗口由 release 或 TTL 收尾。
-- epoch 只在错失授权等恢复场景递增，用于换一条全新租约。
function M.request_id(kind, generation, script_id, epoch)
    local id = PLUGIN_PREFIX .. part(kind) .. ":" .. part(generation) .. ":" .. part(script_id)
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
            if key == "behavior_arbiter" then enabled = value ~= "0" end
        end
        file:close()
    end
    return enabled
end

local function ensure_state(context)
    local session = context.state
    local arbiter = session.behavior_arbiter
    if type(arbiter) ~= "table" then
        arbiter = {granted = false}
        session.behavior_arbiter = arbiter
    end
    if arbiter.enabled == nil then arbiter.enabled = config_enabled(context, session) end
    return arbiter
end

-- spec(kind, slots, score, run_tick) 返回 lib.plugin spec：run_tick 是原入口逻辑（含
-- lib.behavior_session 门禁），intents/决策回调只维护本会话的租约状态。
function M.spec(kind, slots, score, run_tick)
    local plugin_id = PLUGIN_PREFIX .. kind

    local function owns(value)
        return type(value) == "table" and value.plugin == plugin_id
            and type(value.request_id) == "string" and value.request_id ~= ""
    end

    local function release_input(context)
        local player = context.game and context.game.player
        if type(player) == "table" and type(player.stop) == "function" then
            pcall(player.stop, "owned")
        end
    end

    -- 决策只认自己当前的 request_id；让行/抢占同时放开本会话提交的输入。
    local function drop_grant(context, value, stop_input)
        local arbiter = ensure_state(context)
        if not owns(value) or value.request_id ~= arbiter.request_id then return end
        arbiter.granted = false
        if stop_input then release_input(context) end
    end

    return {
        id = plugin_id,
        level = "normal",
        slots = slots,
        score = score,
        ttl_ms = INTENT_TTL_MS,
        intent_interval_ms = INTENT_INTERVAL_MS,
        intents = function(context)
            local arbiter = ensure_state(context)
            if not arbiter.enabled or not arbiter.want or not arbiter.request_id then return nil end
            -- 已授权也继续重发：同一 request_id 在主控侧是租约续期，不重复 grant。
            return {
                level = "normal",
                intent = kind,
                slots = slots,
                score = score,
                ttl_ms = INTENT_TTL_MS,
                request_id = arbiter.request_id,
            }
        end,
        on_grant = function(context, value)
            local arbiter = ensure_state(context)
            if not owns(value) or value.request_id ~= arbiter.request_id then return end
            arbiter.granted = true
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
            local active, status = run_tick(context)
            if not arbiter.enabled then return active, status end
            if active ~= true then
                -- 撤销/结束/交接：停止申请并交回窗口（未授权的悬挂意图也一并撤回）。
                arbiter.want = false
                arbiter.want_generation = nil
                if arbiter.request_id then
                    plugin.release(context, arbiter.request_id)
                    arbiter.request_id = nil
                end
                arbiter.granted = false
                arbiter.waiting_since = nil
                return active, status
            end
            if arbiter.granted then
                arbiter.waiting_since = nil
                return active, status
            end
            -- 授权等待超时：裁决事件可能被本会话错过（例如连续 tick 超限 skip），
            -- 而同一 request_id 的续租会一直维持主控侧窗口。撤回旧租约并换新
            -- request_id 重新申请，避免“持有租约但不动作”无人值守卡死。
            local now = tonumber(context.tick and context.tick.time) or 0
            arbiter.waiting_since = arbiter.waiting_since or now
            if now - arbiter.waiting_since >= GRANT_WAIT_SECONDS then
                if arbiter.request_id then
                    plugin.release(context, arbiter.request_id)
                    arbiter.request_id = nil
                end
                arbiter.epoch = (arbiter.epoch or 0) + 1
                arbiter.waiting_since = nil
                pcall(io_module.event, context, "behavior/arbiter_recover", {
                    kind = kind,
                    reason = "grant_wait_timeout",
                    session_id = context.tick and context.tick.script_id,
                })
            end
            return active, status
        end,
    }
end

return M
