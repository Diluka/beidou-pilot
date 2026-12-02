-- 主控仲裁决策层：收集插件意图，按评分/紧急/排他/外部切换给出裁决。
-- 只做决策与裁决事件，不提交角色动作；动作提交单一写者在 T4 收敛。
-- 主控内每 tick 只能有一个事件总线 poll 入口（本模块），其他模块通过消费者回调接收事件。
local events = require("lib.events")
local M = {}

local DEFAULT_INTENT_TTL_MS = 5000
local EXCLUSIVE_TTL_MS = 10000
local EXTERNAL_TTL_MS = 5000
local DECISION_TTL_MS = 2000
local MAX_DECISIONS = 8
local PREEMPT_MARGIN = 0.1
local AGING_WEIGHT = 0.25
local MAX_AUDIT = 32

-- 生产/影子通道的事件与审计前缀；影子通道不写生产审计。
local PRODUCTION_OPTS = {topic_prefix = "decision.", audit_prefix = "arbiter/"}
local SHADOW_OPTS = {topic_prefix = "decision.shadow.", audit_prefix = nil}

local function finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function valid_id(value, limit)
    if type(value) ~= "string" then return false end
    local length = #value
    return length > 0 and length <= (limit or 128) and value:match("^[%w_.:%-]+$") ~= nil
end

-- 动作槽冲突判定：空槽集是 wildcard（与任何槽冲突，保持旧单持有者语义），
-- 否则两个槽集求交集，非空即冲突。
local function slots_conflict(left, right)
    if #left == 0 or #right == 0 then return true end
    for _, name in ipairs(left) do
        for _, other in ipairs(right) do
            if name == other then return true end
        end
    end
    return false
end

-- 裁决 payload 的 slots 线格式与意图事件一致：逗号分隔字符串，wildcard 显式为空串。
local function slots_text(slots)
    if type(slots) ~= "table" or #slots == 0 then return "" end
    return table.concat(slots, ",")
end

local function now_of(context, deps)
    if deps and deps.now ~= nil then return deps.now end
    local time = context.tick and context.tick.time
    return finite_number(time) and time or 0
end

local function tick_of(context)
    local index = context.tick and context.tick.index
    return type(index) == "number" and index or 0
end

local function new_channel()
    return {
        intents = {},
        holder = nil,
        urgent = nil,
        external_pending = nil,
        decisions = 0,
        over_budget = 0,
        stats = {
            granted = 0,
            yielded = 0,
            preempted = 0,
            released = 0,
            ignored = 0,
            duplicates = 0,
            renewed = 0,
            decisions = 0,
            over_budget = 0,
            pending = 0,
        },
        audit = {},
    }
end

local function ensure_state(context)
    if type(context) ~= "table" or type(context.state) ~= "table" then return nil end
    local state = context.state.arbiter
    if type(state) ~= "table" then
        state = new_channel()
        state.seq = 0
        state.tick = nil
        state.consumer = nil
        state.shadow = new_channel()
        context.state.arbiter = state
    elseif type(state.shadow) ~= "table" then
        state.shadow = new_channel()
    end
    return state
end

local function audit(state, entry)
    if type(entry) ~= "table" then return end
    entry.at = entry.at or os.clock()
    state.audit[#state.audit + 1] = entry
    if #state.audit > MAX_AUDIT then table.remove(state.audit, 1) end
end

local function validate_intent(raw, expected_level)
    if type(raw) ~= "table" then return nil, "not_table" end
    if not valid_id(raw.plugin) then return nil, "invalid_plugin" end
    if not valid_id(raw.request_id) then return nil, "invalid_request_id" end
    local intent = raw.intent
    if not valid_id(intent) then return nil, "invalid_intent" end
    local level = raw.level or expected_level
    if level ~= "normal" and level ~= "urgent" then return nil, "invalid_level" end
    if expected_level and level ~= expected_level then return nil, "level_mismatch" end
    local score = raw.score
    if score == nil then
        score = 0
    elseif not finite_number(score) then
        return nil, "invalid_score"
    end
    local ttl_ms = raw.ttl_ms
    if ttl_ms ~= nil then
        if type(ttl_ms) ~= "number" or ttl_ms % 1 ~= 0 or ttl_ms < 100 or ttl_ms > 60000 then
            return nil, "invalid_ttl"
        end
    end
    if raw.exclusive ~= nil and type(raw.exclusive) ~= "boolean" then return nil, "invalid_exclusive" end
    if raw.preemptible ~= nil and type(raw.preemptible) ~= "boolean" then return nil, "invalid_preemptible" end
    -- 事件总线值只支持浅层标量，插件包装器把动作槽编码为逗号分隔字符串；
    -- 直接注入（测试/内部调用）仍接受字符串表。
    local slots = raw.slots
    if type(slots) == "string" then
        local parsed = {}
        if slots ~= "" then
            for name in slots:gmatch("[^,]+") do
                if not valid_id(name) then return nil, "invalid_slots" end
                parsed[#parsed + 1] = name
            end
        end
        slots = parsed
    elseif slots ~= nil then
        if type(slots) ~= "table" then return nil, "invalid_slots" end
        for _, slot in ipairs(slots) do
            if not valid_id(slot) then return nil, "invalid_slots" end
        end
    end
    return {
        plugin = raw.plugin,
        request_id = raw.request_id,
        level = level,
        intent = intent,
        score = score,
        exclusive = raw.exclusive == true,
        preemptible = raw.preemptible ~= false,
        slots = slots or {},
        ttl_ms = ttl_ms or DEFAULT_INTENT_TTL_MS,
    }
end

local function publish(context, deps, state, kind, payload, level, force, opts)
    if not force and state.decisions >= MAX_DECISIONS then
        state.over_budget = state.over_budget + 1
        state.stats.over_budget = state.over_budget
        return false
    end
    state.decisions = state.decisions + 1
    state.stats.decisions = state.stats.decisions + 1
    opts = opts or PRODUCTION_OPTS
    local topic = (opts.topic_prefix or "decision.") .. kind
    local ok = false
    local api = context.events
    local event_options = { level = level or "normal", ttl_ms = DECISION_TTL_MS }
    if deps and type(deps.publish) == "function" then
        local called, result = pcall(deps.publish, context, topic, payload, event_options)
        ok = called and result ~= nil
    elseif type(api) == "table" and type(api.publish) == "function" then
        local called, result = pcall(api.publish, topic, payload, event_options)
        ok = called and result ~= nil
    end
    payload.at = type(context.tick) == "table" and context.tick.time or nil
    if ok then
        if kind == "grant" then
            state.stats.granted = state.stats.granted + 1
        elseif kind == "yield" then
            state.stats.yielded = state.stats.yielded + 1
        elseif kind == "preempt" then
            state.stats.preempted = state.stats.preempted + 1
        elseif kind == "release" then
            state.stats.released = state.stats.released + 1
        end
        if opts.audit_prefix then
            local log_ok, io_module = pcall(require, "lib.io")
            if log_ok and io_module and type(io_module.event) == "function" then
                pcall(io_module.event, context, opts.audit_prefix .. kind, payload)
            end
        end
    end
    audit(state, {kind = kind, plugin = payload.plugin, request_id = payload.request_id, level = payload.level})
    return ok
end

local function expires_at(intent, now)
    return now + intent.ttl_ms / 1000
end

local function effective_score(intent, tick)
    local waited = tick - (intent.created_tick or tick)
    if waited < 0 then waited = 0 end
    return intent.score + AGING_WEIGHT * waited
end

local function choose_best(state, tick, blocked_slots)
    local best, best_score
    for _, intent in pairs(state.intents) do
        -- urgent 持有期间，与之槽冲突的候选保持等待，不参与本轮排序。
        if not blocked_slots or not slots_conflict(intent.slots, blocked_slots) then
            local score = effective_score(intent, tick)
            if best == nil or score > best_score or (score == best_score and intent.request_id < best.request_id) then
                best, best_score = intent, score
            end
        end
    end
    return best
end

-- 同一 request_id 的意图视为租约续期：刷新到期时间，不重复发布 grant。
-- 意图事件 TTL（总线清理）与这里的持有窗口 TTL 是两回事。
local function renew_lease(state, record, intent, now, exclusive_cap)
    if not record or record.request_id ~= intent.request_id then return false end
    local ttl = intent.ttl_ms or DEFAULT_INTENT_TTL_MS
    if exclusive_cap and record.exclusive then ttl = math.min(ttl, EXCLUSIVE_TTL_MS) end
    record.expires_at = now + ttl / 1000
    state.stats.renewed = state.stats.renewed + 1
    return true
end

local function grant(state, context, deps, intent, level, reason, exclusive, force, now, opts)
    now = now or intent.created_at or 0
    local ttl = intent.ttl_ms or DEFAULT_INTENT_TTL_MS
    local expires = now + ttl / 1000
    if exclusive or intent.exclusive then
        expires = now + math.min(ttl, EXCLUSIVE_TTL_MS) / 1000
    end
    state.holder = {
        plugin = intent.plugin,
        request_id = intent.request_id,
        level = level or intent.level,
        intent = intent.intent,
        score = intent.score,
        exclusive = exclusive == true or intent.exclusive == true,
        preemptible = intent.preemptible,
        slots = intent.slots,
        granted_at = now,
        expires_at = expires,
    }
    publish(context, deps, state, "grant", {
        plugin = intent.plugin,
        request_id = intent.request_id,
        intent = intent.intent,
        level = level or intent.level,
        reason = reason,
        score = intent.score,
        slots = slots_text(intent.slots),
    }, (level == "urgent" or level == "external") and "urgent" or "normal", force, opts)
end

local function release_holder(state, context, deps, reason, force, opts)
    local holder = state.holder
    if not holder then return false end
    state.holder = nil
    publish(context, deps, state, "release", {
        plugin = holder.plugin,
        request_id = holder.request_id,
        intent = holder.intent,
        level = holder.level,
        reason = reason,
        score = holder.score,
        slots = slots_text(holder.slots),
    }, holder.level == "urgent" and "urgent" or "normal", force, opts)
    return true
end

local function expire_pending(state, now)
    local removed = false
    for request_id, intent in pairs(state.intents) do
        if now >= expires_at(intent, intent.created_at or 0) then
            state.intents[request_id] = nil
            removed = true
            state.stats.ignored = state.stats.ignored + 1
        end
    end
    return removed
end

local function handle_release(state, request_id, now)
    if type(request_id) ~= "string" or request_id == "" then return false end
    local released = false
    if state.intents[request_id] then
        state.intents[request_id] = nil
        released = true
    end
    if state.holder and state.holder.request_id == request_id then
        state.release_requested = true
        released = true
    end
    if state.urgent and state.urgent.request_id == request_id then
        state.urgent_release = true
        released = true
    end
    if state.external_pending and state.external_pending.request_id == request_id then
        state.external_pending = nil
        released = true
    end
    return released
end

local function execute_external(state, context, deps, now, opts)
    local request = state.external_pending
    if not request then return false end
    state.external_pending = nil
    if state.holder then
        publish(context, deps, state, "preempt", {
            plugin = state.holder.plugin,
            request_id = state.holder.request_id,
            intent = state.holder.intent,
            level = state.holder.level,
            reason = "external",
            score = state.holder.score,
            slots = slots_text(state.holder.slots),
        }, "urgent", true, opts)
        state.holder = nil
    end
    local intent = {
        plugin = request.plugin or "external",
        request_id = request.request_id,
        level = "external",
        intent = request.intent,
        score = request.score or 0,
        exclusive = true,
        preemptible = false,
        slots = request.slots or {},
        ttl_ms = request.ttl_ms or EXTERNAL_TTL_MS,
        created_at = now,
        created_tick = tick_of(context),
        create_now = now,
    }
    grant(state, context, deps, intent, "external", "external", true, true, now, opts)
    return true
end

-- 外部意图请求规范化：submit_external 与 intent.external 事件共用。事件路径允许
-- ttl_ms=0 表示不额外覆盖外部窗口默认 TTL；直调路径保持原有 ttl 校验。
local function external_request(raw, allow_default_ttl)
    if type(raw) ~= "table" then return nil, "not_table" end
    if raw.plugin ~= nil and not valid_id(raw.plugin) then return nil, "invalid_plugin" end
    if not valid_id(raw.intent) then return nil, "invalid_intent" end
    if raw.request_id ~= nil and not valid_id(raw.request_id) then return nil, "invalid_request_id" end
    local ttl_ms = raw.ttl_ms
    if ttl_ms == 0 and allow_default_ttl then
        ttl_ms = nil
    elseif ttl_ms ~= nil then
        if type(ttl_ms) ~= "number" or ttl_ms % 1 ~= 0 or ttl_ms < 100 or ttl_ms > 60000 then
            return nil, "invalid_ttl"
        end
    end
    local score = raw.score
    if score == nil then
        score = 0
    elseif not finite_number(score) then
        return nil, "invalid_score"
    end
    return {
        plugin = raw.plugin or "external",
        request_id = raw.request_id,
        intent = raw.intent,
        score = score,
        ttl_ms = ttl_ms,
    }
end

-- 外部意图的持有窗口记录（wildcard 槽集，被抢占后不恢复）。
local function external_intent(request)
    return {
        plugin = request.plugin or "external",
        request_id = request.request_id,
        intent = request.intent,
        score = request.score or 0,
        ttl_ms = request.ttl_ms or EXTERNAL_TTL_MS,
        slots = {},
    }
end

-- 外部 latest-only 排队（submit_external 直调路径）：urgent 持有期间只保留最新
-- 一条；否则立即抢占当前 normal/exclusive holder 并授予 external。
-- intent.external 事件路径由 arbitrate 统一执行，保证一次 poll 批量多条只认最后一条。
local function queue_external(state, context, deps, request, now, opts)
    state.external_pending = external_intent(request)
    if state.urgent then return true, "queued_urgent" end
    if state.holder then
        publish(context, deps, state, "preempt", {
            plugin = state.holder.plugin,
            request_id = state.holder.request_id,
            intent = state.holder.intent,
            level = state.holder.level,
            reason = "external",
            score = state.holder.score,
            slots = slots_text(state.holder.slots),
        }, "urgent", true, opts)
        state.holder = nil
    end
    execute_external(state, context, deps, now, opts)
    return true, nil
end

local function collect_intent(state, intent, now, tick)
    if state.intents[intent.request_id] or (state.holder and state.holder.request_id == intent.request_id)
        or (state.urgent and state.urgent.request_id == intent.request_id) then
        state.stats.duplicates = state.stats.duplicates + 1
        return false
    end
    intent.created_at = now
    intent.created_tick = tick
    intent.create_now = now
    state.intents[intent.request_id] = intent
    return true
end

-- 收下一条意图（生产与影子通道共用）：urgent 立即排队，已有 urgent 时忽略；
-- normal 进入候选。request_id 与当前 holder/urgent 相同则续租，不重复授予。
local function intake_intent(state, intent, now, tick)
    if intent.level == "urgent" then
        if state.urgent and renew_lease(state, state.urgent, intent, now, false) then
            return
        end
        if state.urgent or state.pending_urgent then
            state.stats.ignored = state.stats.ignored + 1
        else
            state.pending_urgent = intent
        end
        return
    end
    if not renew_lease(state, state.holder, intent, now, true) then
        collect_intent(state, intent, now, tick)
    end
end

local function arbitrate(state, context, deps, now, tick, opts)
    -- 1) 清理过期意图。
    expire_pending(state, now)
    -- 2) 释放请求与持有者 TTL。
    if state.holder and state.holder.expires_at and now >= state.holder.expires_at then
        release_holder(state, context, deps, "ttl", true, opts)
    end
    if state.urgent and state.urgent.expires_at and now >= state.urgent.expires_at then
        local urgent = state.urgent
        state.urgent = nil
        publish(context, deps, state, "release", {
            plugin = urgent.plugin,
            request_id = urgent.request_id,
            intent = urgent.intent,
            level = "urgent",
            reason = "ttl",
            slots = slots_text(urgent.slots),
        }, "urgent", true, opts)
    end
    -- 3) 收尾显式 release 请求。
    if state.urgent_release then
        state.urgent_release = nil
        local urgent = state.urgent
        state.urgent = nil
        if urgent then
            publish(context, deps, state, "release", {
                plugin = urgent.plugin,
                request_id = urgent.request_id,
                intent = urgent.intent,
                level = "urgent",
                reason = "released",
                slots = slots_text(urgent.slots),
            }, "urgent", true, opts)
        end
    end
    if state.release_requested then
        state.release_requested = nil
        release_holder(state, context, deps, "released", true, opts)
    end
    -- 4) 紧急授予：已有 urgent 时忽略后续 urgent；与当前 holder 槽冲突才抢占，
    --    槽不相交时保留 holder，二者共存。
    if state.pending_urgent then
        local urgent = state.pending_urgent
        state.pending_urgent = nil
        if not state.urgent then
            if state.holder and slots_conflict(state.holder.slots, urgent.slots) then
                publish(context, deps, state, "preempt", {
                    plugin = state.holder.plugin,
                    request_id = state.holder.request_id,
                    intent = state.holder.intent,
                    level = state.holder.level,
                    reason = "urgent",
                    score = state.holder.score,
                    slots = slots_text(state.holder.slots),
                }, "urgent", true, opts)
                state.holder = nil
            end
            urgent.granted_at = now
            urgent.expires_at = expires_at(urgent, now)
            state.urgent = urgent
            publish(context, deps, state, "grant", {
                plugin = urgent.plugin,
                request_id = urgent.request_id,
                intent = urgent.intent,
                level = "urgent",
                reason = "urgent",
                score = urgent.score,
                slots = slots_text(urgent.slots),
            }, "urgent", true, opts)
        else
            state.stats.ignored = state.stats.ignored + 1
        end
    end
    -- 5) 外部 latest-only 请求优先；external 是 wildcard，与 urgent 冲突，urgent 期间只保留最新一条。
    if state.external_pending and not state.urgent then
        execute_external(state, context, deps, now, opts)
        return
    end
    -- 6) 一般仲裁：urgent 持有期间继续，但与之槽冲突的候选保持等待（不授予、不丢弃），
    --    抢占后授予的新 holder 也只会是与 urgent 槽不相交的候选。
    local blocked_slots = state.urgent and state.urgent.slots or nil
    if state.holder then
        if state.holder.level == "external" then return end
        if state.holder.exclusive then return end
        local best = choose_best(state, tick, blocked_slots)
        if not best then return end
        if not state.holder.preemptible then return end
        if effective_score(best, tick) <= state.holder.score + PREEMPT_MARGIN then return end
        if state.decisions + 2 > MAX_DECISIONS then
            state.over_budget = state.over_budget + 1
            state.stats.over_budget = state.over_budget
            return
        end
        local previous = state.holder
        publish(context, deps, state, "yield", {
            plugin = previous.plugin,
            request_id = previous.request_id,
            intent = previous.intent,
            level = previous.level,
            reason = "preempt",
            score = previous.score,
            slots = slots_text(previous.slots),
        }, previous.level == "urgent" and "urgent" or "normal", true, opts)
        state.intents[best.request_id] = nil
        grant(state, context, deps, best, best.level, "preempt", false, true, now, opts)
        return
    end
    local best = choose_best(state, tick, blocked_slots)
    if not best then return end
    if state.decisions + 1 > MAX_DECISIONS then
        state.over_budget = state.over_budget + 1
        state.stats.over_budget = state.over_budget
        return
    end
    state.intents[best.request_id] = nil
    grant(state, context, deps, best, best.level, "grant", false, false, now, opts)
end

local function step_impl(context, deps)
    local state = ensure_state(context)
    if not state then return false, "state_unavailable" end
    local now = now_of(context, deps)
    local tick = tick_of(context)
    if state.tick ~= tick then
        state.tick = tick
        state.decisions = 0
        state.shadow.decisions = 0
    end
    state.stats.pending = 0
    state.shadow.stats.pending = 0
    local api = context.events
    local poll_error
    if type(api) == "table" and type(api.poll) == "function" then
        local received = {}
        local batch, reason = events.drain(context, nil, function(event)
            received[#received + 1] = event
            return true
        end)
        if type(batch) ~= "table" then
            poll_error = reason or "poll_failed"
        end
        for _, event in ipairs(received) do
            local topic = event.topic
            if topic == "intent.normal" or topic == "intent.urgent" then
                local expected = topic == "intent.normal" and "normal" or "urgent"
                local intent, error_reason = validate_intent(event.value, expected)
                if intent then
                    intake_intent(state, intent, now, tick)
                else
                    state.stats.ignored = state.stats.ignored + 1
                    audit(state, {kind = "ignored_intent", reason = error_reason, topic = topic})
                end
            elseif topic == "intent.shadow" then
                -- 影子通道：独立评分/紧急/TTL 状态，不进入任何生产字段。
                local shadow = state.shadow
                local intent, error_reason = validate_intent(event.value, nil)
                if intent then
                    intake_intent(shadow, intent, now, tick)
                else
                    shadow.stats.ignored = shadow.stats.ignored + 1
                    audit(shadow, {kind = "ignored_intent", reason = error_reason, topic = topic})
                end
            elseif topic == "intent.release" then
                local value = event.value
                local request_id = type(value) == "table" and value.request_id or nil
                if type(request_id) == "string" and request_id ~= "" then
                    local target = request_id:sub(1, 7) == "shadow:" and state.shadow or state
                    if target.urgent and target.urgent.request_id == request_id then
                        target.urgent_release = true
                    else
                        handle_release(target, request_id, now)
                    end
                end
            elseif topic == "intent.external" then
                -- 统一外部意图入口（T7）：一次 poll 批量多条时仅最后一条生效；
                -- 这里只排队，由本次 arbitrate 统一执行，urgent 持有期间保留 pending。
                local request, error_reason = external_request(event.value, true)
                if request == nil or type(request.request_id) ~= "string" then
                    state.stats.ignored = state.stats.ignored + 1
                    audit(state, {kind = "ignored_external", reason = error_reason or "invalid_request_id",
                        topic = topic})
                else
                    state.external_pending = external_intent(request)
                end
            else
                local consumer = state.consumer
                if type(consumer) == "function" then
                    pcall(consumer, context, event)
                elseif deps and type(deps.on_event) == "function" then
                    pcall(deps.on_event, context, event)
                end
                audit(state, {kind = "event", topic = topic, source = event.source})
            end
        end
    end
    arbitrate(state, context, deps, now, tick, PRODUCTION_OPTS)
    arbitrate(state.shadow, context, deps, now, tick, SHADOW_OPTS)
    local pending = 0
    for _ in pairs(state.intents) do pending = pending + 1 end
    state.stats.pending = pending
    local shadow_pending = 0
    for _ in pairs(state.shadow.intents) do shadow_pending = shadow_pending + 1 end
    state.shadow.stats.pending = shadow_pending
    if poll_error then return false, poll_error end
    return true, nil
end

function M.step(context, deps)
    local ok, result, reason = pcall(step_impl, context, deps)
    if not ok then return false, tostring(result) end
    return result, reason
end

function M.submit_external(context, request, deps)
    local ok, result, reason = pcall(function()
        local state = ensure_state(context)
        if not state then return false, "state_unavailable" end
        local normalized, error_reason = external_request(request)
        if not normalized then
            return false, error_reason == "not_table" and "invalid_request" or error_reason
        end
        local now = now_of(context, deps)
        state.seq = state.seq + 1
        normalized.request_id = normalized.request_id or "external:" .. state.seq
        return queue_external(state, context, deps, normalized, now, PRODUCTION_OPTS)
    end)
    if not ok then return false, tostring(result) end
    return result, reason
end

function M.set_consumer(context, consumer)
    local state = ensure_state(context)
    if not state then return false end
    if consumer ~= nil and type(consumer) ~= "function" then return false end
    state.consumer = consumer
    return true
end

-- 动作代理租约校验（T4.2c）：只读查询当前 holder/urgent 是否仍把
-- plugin+request_id+slot 授权给调用方。槽集为空是 wildcard；过期但尚未被本轮
-- 仲裁清理的窗口同样视为失效，避免消费者在越界窗口内提交动作。
local function record_holds(record, plugin, request_id, slot, now)
    if not record or record.plugin ~= plugin or record.request_id ~= request_id then return false end
    if record.expires_at and now >= record.expires_at then return false end
    if #record.slots == 0 then return true end
    for _, name in ipairs(record.slots) do
        if name == slot then return true end
    end
    return false
end

function M.lease_valid(context, plugin, request_id, slot)
    local state = context and context.state and context.state.arbiter
    if type(state) ~= "table" then return false, "state_unavailable" end
    if not valid_id(plugin) or not valid_id(request_id) or not valid_id(slot) then
        return false, "invalid_request"
    end
    local now = now_of(context)
    if record_holds(state.holder, plugin, request_id, slot, now)
        or record_holds(state.urgent, plugin, request_id, slot, now) then
        return true
    end
    return false, "lease_invalid"
end

function M.stats(context)
    local state = context and context.state and context.state.arbiter
    if not state then return nil end
    return state.stats
end

return M
