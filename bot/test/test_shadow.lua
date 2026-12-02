package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local real_io = package.loaded["lib.io"]
local audits = {}
package.loaded["lib.io"] = {
    event = function(_, kind, data)
        audits[#audits + 1] = {kind = kind, data = data}
        return true
    end,
}
local shadow = require("lib.shadow_arbiter")

local function new_context()
    local ctx = {
        tick = {index = 1, time = 0, script_id = "main"},
        state = {bot = {mode = "idle", target = nil}},
        game = {character = {hp = 100, max_hp = 100}, player = {calls = 0}},
        events = {published = {}, seq = 0},
    }
    ctx.events.publish = function(topic, value, options)
        -- 与真实 Runtime 一致：事件值只支持浅层标量，嵌套表会让发布失败。
        for key, field in pairs(value) do
            assert(type(field) == "boolean" or type(field) == "number" or type(field) == "string",
                "shadow payload field must be scalar: " .. tostring(key))
        end
        ctx.events.seq = ctx.events.seq + 1
        ctx.events.published[#ctx.events.published + 1] = {
            seq = ctx.events.seq,
            topic = topic,
            value = value,
            options = options,
            source = "main",
        }
        return ctx.events.seq
    end
    return ctx
end

local function advance(ctx, seconds)
    ctx.tick.index = ctx.tick.index + 1
    ctx.tick.time = ctx.tick.time + (seconds or 1)
end

local function intents(ctx, level)
    local list = {}
    for _, event in ipairs(ctx.events.published) do
        if event.topic == "intent.shadow" and event.value.level == level then list[#list + 1] = event.value end
    end
    return list
end

local function last_audit()
    return audits[#audits]
end

-- 1) 正常模式发布 normal 影子意图，request_id/plugin/score 正确；不调用 player。
do
    local ctx = new_context()
    assert(shadow.step(ctx, {mode = "idle", target = nil}) == true)
    local list = intents(ctx, "normal")
    assert(#list == 1, "idle mode publishes one normal intent")
    local intent = list[1]
    assert(intent.plugin == "shadow:idle" and intent.intent == "idle" and intent.score == 0.5,
        "idle shadow intent payload")
    assert(intent.request_id:sub(1, 7) == "shadow:", "shadow intent request id prefix")
    assert(ctx.game.player.calls == 0 and ctx.state.bot.mode == "idle", "shadow must not touch player or bot state")
    assert(last_audit() and last_audit().kind == "arbiter/shadow" and last_audit().data.actual ~= nil,
        "state change writes one audit event")
end

-- 2) 同一 tick 只处理一次。
do
    local ctx = new_context()
    shadow.step(ctx, {mode = "hunt"})
    shadow.step(ctx, {mode = "hunt"})
    assert(#intents(ctx, "normal") == 1, "same tick does not publish twice")
end

-- 3) 状态未变化时 1s 节流；超过后重发；模式变化立即发布。
do
    local ctx = new_context()
    shadow.step(ctx, {mode = "hunt"})
    advance(ctx, 0.1)
    shadow.step(ctx, {mode = "hunt"})
    assert(#intents(ctx, "normal") == 1, "unchanged state is throttled inside 1s")
    advance(ctx, 1.0)
    shadow.step(ctx, {mode = "hunt"})
    assert(#intents(ctx, "normal") == 2, "unchanged state republishes after 1s")
    advance(ctx, 0.1)
    shadow.step(ctx, {mode = "follow", target = "Owner"})
    local list = intents(ctx, "normal")
    assert(#list == 3 and list[#list].intent == "follow" and list[#list].score == 1,
        "mode change publishes immediately")
end

-- 4) 死亡/低血发布 urgent；同状态不重复；恢复后回到 normal。
do
    local ctx = new_context()
    shadow.step(ctx, {mode = "idle"})
    advance(ctx, 0.1)
    shadow.step(ctx, {mode = "dead", dead = true})
    assert(#intents(ctx, "urgent") == 1 and intents(ctx, "urgent")[1].score == 10, "death publishes urgent intent")
    advance(ctx, 0.1)
    shadow.step(ctx, {mode = "dead", dead = true})
    assert(#intents(ctx, "urgent") == 1, "persistent urgent state does not republish")
    advance(ctx, 0.1)
    shadow.step(ctx, {mode = "idle"})
    assert(#intents(ctx, "normal") == 2 and intents(ctx, "normal")[#intents(ctx, "normal")].intent == "idle",
        "recovery publishes normal intent")
end

-- 5) consumer 只接收 shadow: 前缀 decision，并记录授予；urgent 未授予时 divergence=true。
do
    local ctx = new_context()
    shadow.step(ctx, {mode = "dead", dead = true})
    local urgent = intents(ctx, "urgent")[1]
    assert(shadow.consumer(ctx, {topic = "decision.shadow.grant", value = {request_id = "other:1"}}) == false,
        "consumer ignores non-shadow request ids")
    assert(shadow.consumer(ctx, {
        topic = "decision.grant",
        value = {request_id = urgent.request_id, intent = "survival", level = "urgent"},
    }) == false, "consumer ignores production decisions")
    assert(shadow.consumer(ctx, {
        topic = "decision.shadow.grant",
        value = {request_id = urgent.request_id, intent = "survival", level = "urgent"},
    }) == true, "consumer records shadow grant")
    local state = shadow.state(ctx)
    assert(state.granted_request == urgent.request_id and state.last_decision.topic == "decision.shadow.grant",
        "grant is projected")

    advance(ctx, 5.1)
    shadow.step(ctx, {mode = "dead", dead = true})
    local audit = last_audit()
    assert(audit and audit.kind == "arbiter/shadow" and audit.data.divergence == false,
        "granted urgent intent has no divergence")

    -- 新的 urgent request 未获授予时 divergence=true。
    advance(ctx, 0.1)
    shadow.step(ctx, {mode = "idle"})
    advance(ctx, 0.1)
    shadow.step(ctx, {mode = "dead", dead = true})
    local latest_urgent = intents(ctx, "urgent")[#intents(ctx, "urgent")]
    assert(latest_urgent.request_id ~= urgent.request_id, "new urgent state gets a new request id")
    local audit2 = last_audit()
    assert(audit2 and audit2.data.intent and audit2.data.intent.request_id == latest_urgent.request_id
        and audit2.data.divergence == true, "ungranted urgent intent is a divergence")
end

-- 6) 无 event 总线的旧路径 no-op，不抛错。
do
    local ctx = new_context()
    ctx.events = nil
    local ok, reason = shadow.step(ctx, {mode = "idle"})
    assert(ok == false and reason == "events_unavailable", "missing events is a no-op")
end

package.loaded["lib.io"] = real_io
print("shadow arbiters: behavior and divergence ok")
