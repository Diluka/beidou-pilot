package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local arbiter = require("lib.arbiter")
local plugin = require("lib.plugin")

local function new_context()
    local ctx = {
        tick = { index = 0, time = 0 },
        state = {},
        events = { published = {}, inbox = {}, seq = 0 },
    }
    ctx.events.publish = function(topic, value, options)
        ctx.events.seq = ctx.events.seq + 1
        ctx.events.published[#ctx.events.published + 1] = {
            seq = ctx.events.seq,
            topic = topic,
            value = value,
            options = options,
            source = "test",
            published_ms = 0,
        }
        return ctx.events.seq
    end
    ctx.events.poll = function()
        local batch = ctx.events.inbox
        ctx.events.inbox = {}
        local next_seq = 0
        for _, event in ipairs(batch) do
            if type(event.seq) == "number" then next_seq = event.seq end
        end
        return { events = batch, next = next_seq }
    end
    return ctx
end

local function advance(ctx, seconds)
    ctx.tick.index = ctx.tick.index + 1
    ctx.tick.time = ctx.tick.time + (seconds or 1)
end

local function inject(ctx, topic, value)
    ctx.events.seq = ctx.events.seq + 1
    ctx.events.inbox[#ctx.events.inbox + 1] = {
        seq = ctx.events.seq,
        topic = topic,
        value = value,
        source = "plugin-test",
        published_ms = 0,
    }
    return ctx.events.seq
end

local function decisions(ctx, topic)
    local list = {}
    for _, event in ipairs(ctx.events.published) do
        if event.topic == topic then list[#list + 1] = event.value end
    end
    return list
end

local function last_decision(ctx, topic)
    local list = decisions(ctx, topic)
    return list[#list]
end

local function count_decision(ctx, topic, request_id)
    local total = 0
    for _, event in ipairs(ctx.events.published) do
        if event.topic == topic and (request_id == nil or event.value.request_id == request_id) then
            total = total + 1
        end
    end
    return total
end

local function intent(plugin_id, request_id, score, extra)
    local value = {
        plugin = plugin_id,
        request_id = request_id,
        intent = "hunt",
        level = "normal",
        score = score or 0,
        exclusive = false,
        preemptible = true,
    }
    for key, value_ in pairs(extra or {}) do value[key] = value_ end
    return value
end

local function step(ctx)
    local ok, result, reason = arbiter.step(ctx)
    assert(ok == true, "arbiter step must not fail: " .. tostring(result) .. " " .. tostring(reason))
    return result, reason
end

-- 1) 一般冲突：首次授予、阈值内保持、超过阈值后 yield+grant。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("a", "a1", 1.0))
    step(ctx)
    local grant = last_decision(ctx, "decision.grant")
    assert(grant and grant.request_id == "a1", "first normal intent must be granted")
    assert(ctx.state.arbiter.stats.granted == 1)

    advance(ctx)
    inject(ctx, "intent.normal", intent("b", "b1", 1.05))
    step(ctx)
    assert(last_decision(ctx, "decision.grant").request_id == "a1", "score inside margin must not preempt")
    assert(count_decision(ctx, "decision.yield") == 0, "no yield inside margin")

    advance(ctx)
    inject(ctx, "intent.normal", intent("b", "b2", 1.2))
    step(ctx)
    local yield = last_decision(ctx, "decision.yield")
    grant = last_decision(ctx, "decision.grant")
    assert(yield and yield.request_id == "a1" and yield.reason == "preempt", "yield must name the old holder")
    -- b1 已等待一个 tick，aging 后有效分 1.05+0.25 高于 b2 的 1.2，因此授予 b1。
    assert(grant and grant.request_id == "b1", "aging-adjusted waiting intent must take the window")
end

-- 2) aging：等待中的低分意图逐步提高有效分并最终抢占，防饥饿。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("a", "a1", 2.0))
    step(ctx)
    inject(ctx, "intent.normal", intent("b", "b1", 1.8))
    step(ctx)
    assert(last_decision(ctx, "decision.grant").request_id == "a1", "lower score must wait")
    advance(ctx)
    step(ctx)
    assert(last_decision(ctx, "decision.grant").request_id == "a1", "aging below margin must still wait")
    advance(ctx)
    step(ctx)
    assert(last_decision(ctx, "decision.grant").request_id == "b1", "aging must let a waiting intent preempt")
end

-- 3) urgent：立即抢占、第二个 urgent 被忽略、释放后恢复一般仲裁。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("a", "a1", 1))
    step(ctx)
    assert(last_decision(ctx, "decision.grant").request_id == "a1")

    advance(ctx)
    local urgent = intent("survival", "u1", 0, { level = "urgent", intent = "survive" })
    inject(ctx, "intent.urgent", urgent)
    step(ctx)
    local preempt = last_decision(ctx, "decision.preempt")
    assert(preempt and preempt.request_id == "a1" and preempt.reason == "urgent",
        "urgent must preempt the current normal holder")
    assert(last_decision(ctx, "decision.grant").request_id == "u1", "urgent must be granted")
    assert(last_decision(ctx, "decision.grant").level == "urgent")

    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u2", 0, { level = "urgent", intent = "survive" }))
    step(ctx)
    assert(last_decision(ctx, "decision.grant").request_id == "u1", "second urgent must not preempt")
    assert(ctx.state.arbiter.stats.ignored >= 1)

    advance(ctx)
    inject(ctx, "intent.release", { request_id = "u1" })
    inject(ctx, "intent.normal", intent("c", "c1", 1))
    step(ctx)
    local release = last_decision(ctx, "decision.release")
    assert(release and release.request_id == "u1" and release.level == "urgent", "urgent release must be published")
    assert(last_decision(ctx, "decision.grant").request_id == "c1", "normal arbitration must resume after urgent")
end

-- 4) exclusive：普通意图不能抢占；urgent 可以抢占且不恢复旧窗口；TTL 释放后恢复仲裁。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("ex", "e1", 0, { exclusive = true, intent = "loot" }))
    step(ctx)
    assert(last_decision(ctx, "decision.grant").request_id == "e1")

    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "h1", 99))
    step(ctx)
    assert(last_decision(ctx, "decision.grant").request_id == "e1", "exclusive window must not be preempted by normal")

    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u1", 0, { level = "urgent" }))
    step(ctx)
    assert(last_decision(ctx, "decision.preempt").request_id == "e1", "urgent must preempt exclusive")
    local release = last_decision(ctx, "decision.release")
    assert(release == nil, "preempted exclusive window must not be released as a recoverable state")

    advance(ctx)
    inject(ctx, "intent.release", { request_id = "u1" })
    step(ctx)
    assert(count_decision(ctx, "decision.grant", "e1") == 1, "old exclusive window must not be restored")

    -- 独立用例：exclusive 窗口 TTL 到期释放。
    local ctx2 = new_context()
    advance(ctx2)
    inject(ctx2, "intent.normal", intent("ex", "e1", 0, { exclusive = true }))
    step(ctx2)
    advance(ctx2, 11)
    step(ctx2)
    assert(last_decision(ctx2, "decision.release") and last_decision(ctx2, "decision.release").request_id == "e1",
        "exclusive window must be released after its TTL")
end

-- 5) 外部强制切换：latest-only、normal/exclusive 立即让位、urgent 期间保留最新一条。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("a", "a1", 1))
    step(ctx)
    local ok, reason = arbiter.submit_external(ctx, { intent = "debug", request_id = "x1" })
    assert(ok == true and reason == nil, "external request must be accepted")
    local preempt = last_decision(ctx, "decision.preempt")
    assert(preempt and preempt.request_id == "a1" and preempt.reason == "external", "external must preempt normal")
    assert(last_decision(ctx, "decision.grant").level == "external", "external grant level")

    -- latest-only 覆盖：第二个外部请求替换待执行请求。
    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u1", 0, { level = "urgent" }))
    step(ctx)
    assert(last_decision(ctx, "decision.preempt").request_id == "x1", "urgent must preempt external")
    local ok2 = arbiter.submit_external(ctx, { intent = "debug", request_id = "x2" })
    assert(ok2 == true)
    local ok3, queued = arbiter.submit_external(ctx, { intent = "debug", request_id = "x3" })
    assert(ok3 == true and queued == "queued_urgent", "external requests during urgent must queue")

    advance(ctx)
    inject(ctx, "intent.release", { request_id = "u1" })
    step(ctx)
    local external_grant = nil
    for _, event in ipairs(decisions(ctx, "decision.grant")) do
        if event.level == "external" then external_grant = event end
    end
    assert(external_grant and external_grant.request_id == "x3", "latest external request must execute after urgent")
end

-- 6) 非法意图、重复 request_id、TTL 清理与每 tick 裁决上限。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", { intent = "hunt", score = 1 })
    step(ctx)
    assert(ctx.state.arbiter.stats.ignored >= 1 and count_decision(ctx, "decision.grant") == 0,
        "invalid intent must be ignored")

    inject(ctx, "intent.normal", intent("a", "a1", 5))
    inject(ctx, "intent.normal", intent("a", "a1", 5))
    step(ctx)
    assert(ctx.state.arbiter.stats.duplicates >= 1, "duplicate request_id must be deduplicated")
    assert(count_decision(ctx, "decision.grant", "a1") == 1)

    advance(ctx, 6) -- 超过默认意图 TTL，持有窗口也到期
    local pending_before = ctx.state.arbiter.stats.pending
    step(ctx)
    assert(pending_before == 0, "expired pending intents are cleaned on tick")

    local ctx2 = new_context()
    advance(ctx2)
    for i = 1, 20 do
        inject(ctx2, "intent.normal", intent("p" .. i, "r" .. i, 100 - i))
    end
    step(ctx2)
    assert(ctx2.state.arbiter.stats.decisions <= 8, "per-tick decision cap must hold")
    assert(count_decision(ctx2, "decision.grant") == 1, "at most one normal holder is granted per tick")
end

-- 7) 插件包装器：intents 发布、decision 回调分发、release 辅助。
do
    local ctx = new_context()
    local granted, yielded, preempted, released
    local spec = {
        describe = function()
            return { id = "demo", events = { "custom.topic" } }
        end,
        intents = function()
            return { { intent = "hunt", score = 3 } }
        end,
        tick = function()
            return "running"
        end,
        on_grant = function(_, value)
            granted = value
        end,
        on_yield = function(_, value)
            yielded = value
        end,
        on_preempt = function(_, value)
            preempted = value
        end,
        on_release = function(_, value)
            released = value
        end,
    }
    assert(plugin.run(ctx, spec) == "running")
    local published = nil
    for _, event in ipairs(ctx.events.published) do
        if event.topic == "intent.normal" then published = event end
    end
    assert(published and published.value.plugin == "demo" and published.value.intent == "hunt"
        and published.value.score == 3 and type(published.value.request_id) == "string",
        "plugin wrapper must publish intents with a generated request_id")

    inject(ctx, "decision.grant", { request_id = "demo:1", level = "normal" })
    inject(ctx, "decision.yield", { request_id = "demo:1", reason = "preempt" })
    inject(ctx, "decision.preempt", { request_id = "demo:1", reason = "urgent" })
    inject(ctx, "decision.release", { request_id = "demo:1", reason = "ttl" })
    plugin.run(ctx, spec)
    assert(granted and yielded and preempted and released, "decision callbacks must be dispatched")

    local before = #ctx.events.published
    assert(plugin.release(ctx, "demo:1"))
    assert(#ctx.events.published == before + 1 and ctx.events.published[#ctx.events.published].topic == "intent.release",
        "plugin release must publish intent.release")

    -- 单意图表形式（每个插件会话一个 spec，使用独立 context）。
    local ctx3 = new_context()
    local single = {
        describe = function() return { id = "single" } end,
        intents = function() return { intent = "idle", score = 1 } end,
        tick = function() return "running" end,
    }
    plugin.run(ctx3, single)
    local picked = nil
    for _, event in ipairs(ctx3.events.published) do
        if event.topic == "intent.normal" and event.value.plugin == "single" then picked = event end
    end
    assert(picked and picked.value.intent == "idle", "single intent table must be published")
end


-- 事件值只支持浅层标量：插件包装器把动作槽编码为逗号分隔字符串，仲裁器解码。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("slots", "s1", 1, { slots = "move_x,attack" }))
    step(ctx)
    local holder = ctx.state.arbiter.holder
    assert(holder and holder.plugin == "slots", "comma separated slots intent must be granted")
    assert(#holder.slots == 2 and holder.slots[1] == "move_x" and holder.slots[2] == "attack",
        "comma separated slots must be decoded into a slot list")

    local invalid = new_context()
    advance(invalid)
    inject(invalid, "intent.normal", intent("slots", "s2", 1, { slots = "move x" }))
    step(invalid)
    assert(invalid.state.arbiter.holder == nil, "invalid slot names must be ignored")
end

print("arbiter tests passed")

-- 8) 意图发布默认节流：默认 1s 内不重复发布，spec.intent_interval_ms 可覆盖。
do
    local ctx = new_context()
    local calls = 0
    local spec = {
        describe = function() return { id = "throttle" } end,
        intents = function()
            calls = calls + 1
            return { intent = "hunt", score = 1 }
        end,
        tick = function() return "running" end,
    }
    ctx.tick.time = 0
    plugin.run(ctx, spec)
    assert(calls == 1, "first intent tick runs immediately")
    ctx.tick.time = 0.5
    plugin.run(ctx, spec)
    assert(calls == 1, "intents throttle inside the default 1s interval")
    ctx.tick.time = 1.1
    plugin.run(ctx, spec)
    assert(calls == 2, "intents republish after the interval")

    local fast = { describe = function() return { id = "fast" } end, intent_interval_ms = 0,
        intents = function() return { intent = "hunt", score = 1 } end, tick = function() return "running" end }
    local ctx2 = new_context()
    local fast_calls = 0
    fast.intents = function() fast_calls = fast_calls + 1; return { intent = "hunt", score = 1 } end
    ctx2.tick.time = 0
    plugin.run(ctx2, fast)
    ctx2.tick.time = 0.01
    plugin.run(ctx2, fast)
    assert(fast_calls == 2, "intent_interval_ms=0 publishes every tick")
end

-- 9) 影子通道隔离：影子意图只使用独立状态与 decision.shadow.*，不触碰生产仲裁。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("prod", "p1", 1.0))
    step(ctx)
    assert(ctx.state.arbiter.holder.request_id == "p1", "production holder granted")
    local production_grants = #decisions(ctx, "decision.grant")

    advance(ctx)
    inject(ctx, "intent.shadow", intent("shadow:mode", "shadow:1", 9.0, {level = "normal"}))
    step(ctx)
    assert(ctx.state.arbiter.holder.request_id == "p1", "shadow intent must not touch production holder")
    assert(#decisions(ctx, "decision.grant") == production_grants, "shadow must not emit production decisions")
    local shadow_holder = ctx.state.arbiter.shadow.holder
    assert(shadow_holder and shadow_holder.request_id == "shadow:1", "shadow channel grants independently")
    assert(count_decision(ctx, "decision.shadow.grant", "shadow:1") == 1, "shadow decision uses shadow topic")
    assert(count_decision(ctx, "decision.shadow.grant", "p1") == 0, "production request id is not shadow decision")
    assert(ctx.state.arbiter.intents["shadow:1"] == nil and ctx.state.arbiter.intents["p1"] == nil,
        "channels do not mix intents")

    advance(ctx)
    local production_preempts = #decisions(ctx, "decision.preempt")
    inject(ctx, "intent.shadow", intent("shadow:survival", "shadow:u1", 10.0, {level = "urgent"}))
    step(ctx)
    assert(ctx.state.arbiter.shadow.urgent and ctx.state.arbiter.shadow.urgent.request_id == "shadow:u1",
        "shadow urgent is granted in shadow channel")
    assert(ctx.state.arbiter.holder.request_id == "p1", "shadow urgent must not preempt production holder")
    assert(#decisions(ctx, "decision.preempt") == production_preempts, "no production preempt from shadow urgent")
    assert(count_decision(ctx, "decision.shadow.preempt", "shadow:1") == 1, "shadow preempts its own holder")
    assert(ctx.state.arbiter.shadow.holder == nil, "shadow holder cleared by shadow urgent")

    advance(ctx)
    local shadow_urgent = ctx.state.arbiter.shadow.urgent
    inject(ctx, "intent.urgent", intent("prod", "pu1", 10.0, {level = "urgent"}))
    step(ctx)
    assert(ctx.state.arbiter.urgent and ctx.state.arbiter.urgent.request_id == "pu1", "production urgent granted")
    assert(ctx.state.arbiter.shadow.urgent == shadow_urgent, "production urgent must not touch shadow urgent")

    inject(ctx, "intent.release", {request_id = "shadow:u1"})
    step(ctx)
    assert(ctx.state.arbiter.shadow.urgent == nil, "shadow release routes to shadow channel")
    assert(ctx.state.arbiter.urgent and ctx.state.arbiter.urgent.request_id == "pu1",
        "production urgent unchanged by shadow release")

    inject(ctx, "intent.release", {request_id = "pu1"})
    step(ctx)
    assert(ctx.state.arbiter.urgent == nil, "production release routes to production channel")
end
