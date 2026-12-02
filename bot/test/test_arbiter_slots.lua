package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local arbiter = require("lib.arbiter")

-- 仲裁器动作槽（slots）裁决与租约续期契约测试。
-- 事件值只支持浅层标量：这里在 publish 处校验裁决 payload 没有嵌套表，
-- slots 必须是逗号分隔字符串（wildcard 为空字符串）。

local function new_context()
    local ctx = {
        tick = { index = 0, time = 0 },
        state = {},
        events = { published = {}, inbox = {}, seq = 0 },
    }
    ctx.events.publish = function(topic, value, options)
        for key, field in pairs(value) do
            assert(type(field) == "boolean" or type(field) == "number" or type(field) == "string",
                "decision payload field must be scalar: " .. tostring(key))
        end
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
    for _, event in ipairs(decisions(ctx, topic)) do
        if request_id == nil or event.request_id == request_id then total = total + 1 end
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
    for key, field in pairs(extra or {}) do value[key] = field end
    return value
end

local function step(ctx)
    local ok, result, reason = arbiter.step(ctx)
    assert(ok == true, "arbiter step must not fail: " .. tostring(result) .. " " .. tostring(reason))
    return result, reason
end

-- 1) 槽不相交共存：normal {move,skill,pickup} 持有期间 urgent {item} 到达，
--    不 preempt，holder 保留；两条 grant 的 slots 都是逗号字符串。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "n1", 1, { slots = "move,skill,pickup" }))
    step(ctx)
    local grant = last_decision(ctx, "decision.grant")
    assert(grant and grant.request_id == "n1" and grant.slots == "move,skill,pickup",
        "normal grant must carry its comma separated slots")
    assert(ctx.state.arbiter.holder and #ctx.state.arbiter.holder.slots == 3,
        "holder slots are decoded into a slot list")

    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u1", 100,
        { level = "urgent", intent = "sustain", slots = "item" }))
    step(ctx)
    assert(count_decision(ctx, "decision.preempt") == 0,
        "disjoint urgent slots must not preempt the normal holder")
    assert(ctx.state.arbiter.holder and ctx.state.arbiter.holder.request_id == "n1",
        "normal holder survives while urgent holds disjoint slots")
    assert(ctx.state.arbiter.urgent and ctx.state.arbiter.urgent.request_id == "u1",
        "urgent is granted alongside the normal holder")
    grant = last_decision(ctx, "decision.grant")
    assert(grant.request_id == "u1" and grant.level == "urgent" and grant.slots == "item",
        "urgent grant must carry its slots")
    for _, event in ipairs(ctx.events.published) do
        if event.topic:sub(1, 9) == "decision." then
            assert(type(event.value.slots) == "string", "all decision payloads carry slots strings")
        end
    end
end

-- 1b) 共存窗口的结束边界：urgent 按 TTL 到期只释放自己，不连带释放不相交的 holder。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "n1", 1, { slots = "move" }))
    step(ctx)
    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u1", 100,
        { level = "urgent", slots = "item", ttl_ms = 2000 }))
    step(ctx)
    assert(ctx.state.arbiter.holder.request_id == "n1"
        and ctx.state.arbiter.urgent.request_id == "u1")

    advance(ctx)
    step(ctx)
    assert(ctx.state.arbiter.urgent ~= nil, "urgent lease still valid before its TTL")

    advance(ctx)
    step(ctx)
    local release = last_decision(ctx, "decision.release")
    assert(ctx.state.arbiter.urgent == nil and release and release.request_id == "u1"
        and release.slots == "item", "expired urgent releases only its own window")
    assert(ctx.state.arbiter.holder and ctx.state.arbiter.holder.request_id == "n1",
        "disjoint holder survives urgent TTL release")
end

-- 2) 槽冲突抢占：具体槽相交、holder wildcard、urgent wildcard 三种情况都先 preempt
--    再授予 urgent；wildcard 裁决 slots 为空字符串。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "h1", 1, { slots = "move,item" }))
    step(ctx)
    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u1", 100,
        { level = "urgent", slots = "item" }))
    step(ctx)
    local preempt = last_decision(ctx, "decision.preempt")
    assert(preempt and preempt.request_id == "h1" and preempt.reason == "urgent",
        "overlapping slots must preempt the normal holder")
    assert(preempt.slots == "move,item", "preempt payload carries the preempted holder slots")
    assert(ctx.state.arbiter.holder == nil and ctx.state.arbiter.urgent.request_id == "u1",
        "conflicting holder is cleared before the urgent grant")

    local wildcard_ctx = new_context()
    advance(wildcard_ctx)
    inject(wildcard_ctx, "intent.normal", intent("hunt", "h2", 1))
    step(wildcard_ctx)
    advance(wildcard_ctx)
    inject(wildcard_ctx, "intent.urgent", intent("survival", "u2", 100,
        { level = "urgent", slots = "item" }))
    step(wildcard_ctx)
    preempt = last_decision(wildcard_ctx, "decision.preempt")
    assert(preempt and preempt.request_id == "h2" and preempt.slots == "",
        "wildcard holder conflicts with any slot set and reports empty slots")

    local urgent_wildcard_ctx = new_context()
    advance(urgent_wildcard_ctx)
    inject(urgent_wildcard_ctx, "intent.normal",
        intent("hunt", "h3", 1, { slots = "move" }))
    step(urgent_wildcard_ctx)
    advance(urgent_wildcard_ctx)
    inject(urgent_wildcard_ctx, "intent.urgent", intent("survival", "u3", 100, { level = "urgent" }))
    step(urgent_wildcard_ctx)
    preempt = last_decision(urgent_wildcard_ctx, "decision.preempt")
    assert(preempt and preempt.request_id == "h3" and preempt.slots == "move",
        "wildcard urgent conflicts with a concrete holder")
    local grant = last_decision(urgent_wildcard_ctx, "decision.grant")
    assert(grant.request_id == "u3" and grant.slots == "",
        "wildcard urgent grant reports empty slots")
end

-- 3) urgent 持有期间一般仲裁继续：不相交候选可授予；冲突候选等待（不丢弃），
--    urgent 结束后按评分抢占恢复。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u1", 100,
        { level = "urgent", slots = "item" }))
    step(ctx)
    assert(ctx.state.arbiter.urgent.request_id == "u1" and ctx.state.arbiter.holder == nil)

    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "m1", 1, { slots = "move" }))
    step(ctx)
    local grant = last_decision(ctx, "decision.grant")
    assert(grant.request_id == "m1" and grant.slots == "move",
        "general intent with disjoint slots is granted during urgent")
    assert(ctx.state.arbiter.holder.request_id == "m1"
        and ctx.state.arbiter.urgent.request_id == "u1", "holder and urgent coexist")

    advance(ctx)
    inject(ctx, "intent.normal", intent("loot", "i1", 50, { slots = "item" }))
    step(ctx)
    assert(ctx.state.arbiter.intents["i1"] ~= nil,
        "conflicting general intent must stay pending, not be dropped")
    assert(count_decision(ctx, "decision.grant", "i1") == 0,
        "conflicting general intent must not be granted during urgent")
    assert(ctx.state.arbiter.holder.request_id == "m1",
        "waiting conflicting intent must not preempt the disjoint holder")

    advance(ctx)
    inject(ctx, "intent.release", { request_id = "u1" })
    step(ctx)
    local release = last_decision(ctx, "decision.release")
    assert(release and release.request_id == "u1" and release.level == "urgent"
        and release.slots == "item", "urgent release reports its slots")
    local yield = last_decision(ctx, "decision.yield")
    grant = last_decision(ctx, "decision.grant")
    assert(yield and yield.request_id == "m1" and yield.slots == "move",
        "released urgent resumes general preemption")
    assert(grant and grant.request_id == "i1" and grant.slots == "item",
        "previously conflicting intent is granted after urgent ends")
end

-- 3b) urgent 期间的一般抢占：新 holder 必须与 urgent 槽不相交。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u1", 100,
        { level = "urgent", slots = "item" }))
    step(ctx)
    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "m1", 5, { slots = "move,skill" }))
    step(ctx)
    assert(ctx.state.arbiter.holder.request_id == "m1")
    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "s1", 100, { slots = "skill" }))
    step(ctx)
    local yield = last_decision(ctx, "decision.yield")
    local grant = last_decision(ctx, "decision.grant")
    assert(yield and yield.request_id == "m1" and yield.slots == "move,skill")
    assert(grant and grant.request_id == "s1" and grant.slots == "skill",
        "general preemption continues during urgent with disjoint slots")
    assert(ctx.state.arbiter.urgent.request_id == "u1",
        "urgent window survives general preemption")
end

-- 4) wildcard 旧语义回归：无 slots 的 holder 与 urgent 互相冲突，urgent 期间
--    wildcard 一般候选全部等待，urgent 释放后恢复授予。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "w1", 1))
    step(ctx)
    assert(last_decision(ctx, "decision.grant").slots == "",
        "legacy normal grant reports empty wildcard slots")
    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "wu1", 100, { level = "urgent" }))
    step(ctx)
    assert(last_decision(ctx, "decision.preempt").request_id == "w1",
        "legacy wildcard urgent still preempts the holder")
    assert(ctx.state.arbiter.holder == nil and ctx.state.arbiter.urgent.request_id == "wu1")
    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "w2", 100))
    step(ctx)
    assert(count_decision(ctx, "decision.grant", "w2") == 0
        and ctx.state.arbiter.intents["w2"] ~= nil,
        "legacy wildcard urgent still freezes general grants")
    advance(ctx)
    inject(ctx, "intent.release", { request_id = "wu1" })
    step(ctx)
    local grant = last_decision(ctx, "decision.grant")
    assert(grant and grant.request_id == "w2" and grant.slots == "",
        "general arbitration resumes after legacy wildcard urgent")
end

-- 5) 租约续期（一般持有者）：同 request_id 只刷新 expires_at，不重复 grant；
--    停止续期后按 TTL 释放，release payload 带 slots。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "r1", 1, { slots = "move", ttl_ms = 2000 }))
    step(ctx)
    local holder = ctx.state.arbiter.holder
    assert(holder and holder.request_id == "r1" and holder.expires_at == 3,
        "holder lease expires 2s after the grant tick")
    assert(count_decision(ctx, "decision.grant", "r1") == 1)

    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "r1", 1, { slots = "move", ttl_ms = 2000 }))
    step(ctx)
    holder = ctx.state.arbiter.holder
    assert(holder and holder.expires_at == 4, "same request_id refreshes the holder lease")
    assert(count_decision(ctx, "decision.grant", "r1") == 1, "renewal must not publish a second grant")
    assert(ctx.state.arbiter.stats.renewed == 1)

    advance(ctx)
    step(ctx)
    assert(ctx.state.arbiter.holder and ctx.state.arbiter.holder.request_id == "r1",
        "renewed holder survives the original expiry tick")

    advance(ctx)
    step(ctx)
    local release = last_decision(ctx, "decision.release")
    assert(ctx.state.arbiter.holder == nil and release and release.request_id == "r1"
        and release.reason == "ttl" and release.slots == "move",
        "holder is released with slots after the renewed lease expires")
end

-- 6) 租约续期（urgent 持有者）：同 request_id 不重复 grant、不计 ignored，
--    停止续期后按 TTL 释放。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u1", 100,
        { level = "urgent", slots = "item", ttl_ms = 2000 }))
    step(ctx)
    assert(ctx.state.arbiter.urgent and ctx.state.arbiter.urgent.expires_at == 3)
    assert(count_decision(ctx, "decision.grant", "u1") == 1)
    local ignored = ctx.state.arbiter.stats.ignored

    advance(ctx)
    inject(ctx, "intent.urgent", intent("survival", "u1", 100,
        { level = "urgent", slots = "item", ttl_ms = 2000 }))
    step(ctx)
    assert(ctx.state.arbiter.urgent.expires_at == 4, "same request_id refreshes the urgent lease")
    assert(count_decision(ctx, "decision.grant", "u1") == 1, "urgent renewal must not republish grant")
    assert(ctx.state.arbiter.stats.ignored == ignored,
        "urgent renewal is not an ignored second urgent")
    assert(ctx.state.arbiter.stats.renewed == 1)

    advance(ctx)
    step(ctx)
    assert(ctx.state.arbiter.urgent and ctx.state.arbiter.urgent.request_id == "u1",
        "renewed urgent survives the original expiry tick")

    advance(ctx)
    step(ctx)
    local release = last_decision(ctx, "decision.release")
    assert(ctx.state.arbiter.urgent == nil and release and release.request_id == "u1"
        and release.reason == "ttl" and release.slots == "item",
        "urgent is released with slots after the renewed lease expires")
end

-- 7) 影子通道复用同一裁决逻辑且保持隔离：影子侧的续期不影响生产持有者。
do
    local ctx = new_context()
    advance(ctx)
    inject(ctx, "intent.normal", intent("hunt", "p1", 1))
    step(ctx)
    assert(ctx.state.arbiter.holder.request_id == "p1")
    local production_grants = count_decision(ctx, "decision.grant", "p1")

    advance(ctx)
    local shadow_intent = intent("shadow:idle", "shadow:r1", 1, { ttl_ms = 2000 })
    inject(ctx, "intent.shadow", shadow_intent)
    step(ctx)
    assert(ctx.state.arbiter.shadow.holder.request_id == "shadow:r1",
        "shadow channel grants its own holder")

    advance(ctx)
    inject(ctx, "intent.shadow", intent("shadow:idle", "shadow:r1", 1, { ttl_ms = 2000 }))
    step(ctx)
    assert(count_decision(ctx, "decision.shadow.grant", "shadow:r1") == 1,
        "shadow renewal must not republish a grant")
    assert(ctx.state.arbiter.shadow.stats.renewed == 1)
    assert(ctx.state.arbiter.stats.renewed == 0, "shadow renewal must not touch production stats")
    assert(ctx.state.arbiter.holder.request_id == "p1"
        and count_decision(ctx, "decision.grant", "p1") == production_grants,
        "shadow renewal must not touch the production holder")
end

print("arbiter slot lease tests passed")
