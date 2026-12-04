package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.2b：生存侧车把 item 槽用药切成“紧急意图 + 主控授权”。
-- 用假事件总线模拟主控：survival 发布 intent.urgent -> 测试注入 decision.grant
-- -> 之后的下一次 tick 才允许 use_item(id)；需求解除后主动 intent.release。
-- 同时覆盖回退开关、无事件总线的旧路径，以及主控缺席时的安全降级。

local ROOT = "tmp/bot-survival-arbiter-test"
os.execute("rm -rf " .. ROOT)

local function new_bus()
    local bus = {events = {}, cursor = 0, next_seq = 0}
    function bus.publish(topic, value, options)
        -- 与真实 Runtime 一致：事件值只支持浅层标量，嵌套表会让发布失败。
        for key, field in pairs(value) do
            assert(type(field) == "boolean" or type(field) == "number" or type(field) == "string",
                "arbitration payload field must be scalar: " .. tostring(key))
        end
        bus.next_seq = bus.next_seq + 1
        bus.events[#bus.events + 1] = {
            seq = bus.next_seq,
            topic = topic,
            level = options and options.level or "normal",
            source = "test",
            value = value,
            published_ms = 0,
        }
        return bus.next_seq
    end
    function bus.poll()
        local batch = {}
        for _, event in ipairs(bus.events) do
            if event.seq > bus.cursor then
                batch[#batch + 1] = event
                bus.cursor = event.seq
                if #batch >= 32 then break end
            end
        end
        return {events = batch, next = bus.cursor}
    end
    return bus
end

local function last_event(bus, topic, plugin)
    for index = #bus.events, 1, -1 do
        local event = bus.events[index]
        if event.topic == topic and (plugin == nil or event.value.plugin == plugin) then return event end
    end
end

local function count_topic(bus, topic)
    local count = 0
    for _, event in ipairs(bus.events) do
        if event.topic == topic then count = count + 1 end
    end
    return count
end

local function inject(bus, topic, value)
    return bus.publish(topic, value, {level = "urgent"})
end

local function new_context(options)
    options = options or {}
    local calls = {}
    local player = {
        use_item = function(id)
            -- nil 是释放槽位；用字符串占位，避免 Lua 表无法保存 nil 元素。
            calls[#calls + 1] = id == nil and "release" or id
            return true
        end,
        stop = function() return true end,
    }
    local context = {
        tick = {time = 0, index = 0, script_id = "survival-arbiter-test",
            session_status = function() return {status = "running"} end},
        state = {bot_root = options.root},
        events = options.bus,
        game = {
            character = {hp = options.hp or 50, max_hp = 100, mp = 40, max_mp = 100},
            inventory = {status = "ok", items = {
                {item_id = 2000000, quantity = 10},
                {item_id = 2000001, quantity = 10},
            }},
            world = {ready = true, map_id = 100, scene_generation = 1},
            player = player,
            log = function() end,
        },
    }
    return context, calls
end

local function tick(context, survival, count)
    for _ = 1, count or 1 do
        context.tick.time = context.tick.time + 0.1
        context.tick.index = context.tick.index + 1
        survival.step(context)
    end
end

local function count_use(calls, item_id)
    local count = 0
    for _, id in ipairs(calls) do
        if id == item_id then count = count + 1 end
    end
    return count
end

local function last_call(calls)
    return calls[#calls]
end

local function event_log(root)
    local file = io.open(root .. "/events.jsonl", "r")
    if not file then return "" end
    local text = file:read("*a")
    file:close()
    return text
end

local function prepare_root(name, extra)
    local root = ROOT .. "/" .. name
    os.execute("mkdir -p " .. root)
    local file = assert(io.open(root .. "/config.conf", "w"))
    -- 本用例覆盖 T4.2b 的本地直提路径；动作代理由 test_action_proxy.lua 覆盖。
    file:write("hp_item=2000000\nmp_item=2000001\naction_proxy=0\n" .. (extra or ""))
    file:close()
    return root
end

local function fresh_survival()
    package.loaded["legacy.lib.survival"] = nil
    return require("legacy.lib.survival")
end

-- 1) 未授权时不提交消耗动作，只发紧急意图；授权后下一次 tick 才用药。
local bus = new_bus()
local context, calls = new_context({root = prepare_root("grant"), bus = bus})
local survival = fresh_survival()
tick(context, survival, 10)
assert(#calls == 0, "unauthorized survival must not submit item consumption")
assert(count_topic(bus, "intent.urgent") >= 1, "survival must request an urgent intent")
assert(context.state.survival_arbiter.want == true, "blocked consumption must be remembered as want")
local urgent = last_event(bus, "intent.urgent", "survival")
assert(urgent ~= nil and urgent.value.level == "urgent" and urgent.value.intent == "sustain",
    "urgent intent must identify the survival plugin and its intent")
assert(urgent.value.slots == "item", "survival urgent intent declares the item slot")
inject(bus, "decision.grant", {
    plugin = "survival", request_id = urgent.value.request_id, intent = "sustain",
    level = "urgent", reason = "urgent",
})
tick(context, survival, 3)
assert(context.state.survival_arbiter.granted == true, "grant must authorize the item slot")
assert(count_use(calls, 2000000) >= 1, "granted survival must submit the HP potion")

-- 2) 需求解除后主动释放：不再消耗药品，并发布 intent.release 交回窗口。
local hp_uses = count_use(calls, 2000000)
context.game.character.hp = 90
tick(context, survival, 6)
assert(count_use(calls, 2000000) == hp_uses, "survival must stop consuming after the need clears")
local released = last_event(bus, "intent.release")
assert(released ~= nil and released.value.request_id == urgent.value.request_id,
    "survival must release the granted request when the need clears")
assert(context.state.survival_arbiter.granted == false, "release must drop the local grant")
inject(bus, "decision.release", {
    plugin = "survival", request_id = urgent.value.request_id, intent = "sustain",
    level = "urgent", reason = "released",
})
tick(context, survival, 1)
assert(context.state.survival_arbiter.granted == false, "release decision must keep the grant cleared")

-- 3) 被抢占时释放自己占用的 item 槽，不留下按住的物品。
bus = new_bus()
local preempt_context, preempt_calls = new_context({root = prepare_root("preempt"), bus = bus})
survival = fresh_survival()
tick(preempt_context, survival, 10)
local preempt_urgent = last_event(bus, "intent.urgent", "survival")
inject(bus, "decision.grant", {
    plugin = "survival", request_id = preempt_urgent.value.request_id, intent = "sustain",
    level = "urgent", reason = "urgent",
})
tick(preempt_context, survival, 3)
inject(bus, "decision.preempt", {
    plugin = "survival", request_id = preempt_urgent.value.request_id, intent = "sustain",
    level = "urgent", reason = "external",
})
tick(preempt_context, survival, 1)
assert(preempt_context.state.survival_arbiter.granted == false, "preempt must drop the grant")
assert(last_call(preempt_calls) == "release", "preempt must release the item slot")

-- 4) 回退开关 survival_arbiter=0：直接提交旧路径，不发布意图。
local fallback_root = prepare_root("fallback", "survival_arbiter=0\n")
bus = new_bus()
local fallback_context, fallback_calls = new_context({root = fallback_root, bus = bus})
survival = fresh_survival()
tick(fallback_context, survival, 4)
assert(count_use(fallback_calls, 2000000) >= 1, "fallback must submit the potion directly")
assert(count_topic(bus, "intent.urgent") == 0, "fallback must not publish arbitration intents")

-- 5) 没有事件总线的旧路径：直接提交，不要求仲裁。
local legacy_context, legacy_calls = new_context({root = prepare_root("legacy"), bus = nil})
survival = fresh_survival()
tick(legacy_context, survival, 4)
assert(count_use(legacy_calls, 2000000) >= 1, "missing event bus must keep the legacy direct path")

-- 6) 主控缺席：申请超过 5 秒没有裁决，自动降级为直接提交并记录事件。
bus = new_bus()
local absent_context, absent_calls = new_context({root = prepare_root("absent"), bus = bus})
survival = fresh_survival()
tick(absent_context, survival, 45) -- 4.5s：仍在等待授权
assert(count_use(absent_calls, 2000000) == 0, "survival must wait for arbitration before degrading")
tick(absent_context, survival, 15) -- 6.0s：超过降级阈值
assert(absent_context.state.survival_arbiter.degraded == true, "missing controller must degrade")
assert(count_use(absent_calls, 2000000) >= 1, "missing controller must degrade to direct consumption")
local degraded_log = event_log(absent_context.state.bot_root)
assert(degraded_log:find('"survival/arbiter_degrade"', 1, true) ~= nil
    and degraded_log:find("grant_unavailable", 1, true) ~= nil,
    "degradation must be observable through a named event")
absent_context.game.character.hp = 90
tick(absent_context, survival, 6)
assert(absent_context.state.survival_arbiter.degraded == false, "degradation must reset after the need clears")

-- 7) 授权超时：授权后再无主控消息，超过 6 秒降级并记录原因。
bus = new_bus()
local stale_context, stale_calls = new_context({root = prepare_root("stale"), bus = bus})
survival = fresh_survival()
tick(stale_context, survival, 10)
local stale_urgent = last_event(bus, "intent.urgent", "survival")
inject(bus, "decision.grant", {
    plugin = "survival", request_id = stale_urgent.value.request_id, intent = "sustain",
    level = "urgent", reason = "urgent",
})
tick(stale_context, survival, 65) -- 6.5s 不再收到主控消息
assert(stale_context.state.survival_arbiter.degraded == true, "stale grant must degrade")
local timeout_log = event_log(stale_context.state.bot_root)
assert(timeout_log:find('"survival/arbiter_degrade"', 1, true) ~= nil
    and timeout_log:find("grant_timeout", 1, true) ~= nil,
    "stale grant degradation must report grant_timeout")
assert(count_use(stale_calls, 2000000) >= 1, "stale grant must keep the character alive")

os.execute("rm -rf " .. ROOT)
print("survival arbitration tests passed")
