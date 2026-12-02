package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.2b 行为会话一般意图门禁契约测试。
-- 用真实 lib.arbiter 模拟主控、假事件总线模拟 Runtime（publish 处拒绝非标量
-- payload），行为侧走真实 lib.plugin.run + lib.behavior_session 门禁，验证：
-- 未授权不提交动作、grant 后下一 tick 才执行、同 request_id 1s 重发续租且不
-- 重复 grant、urgent item 槽不抢占行为、撤销/结束释放租约、behavior_arbiter=0
-- 与无事件总线回退旧路径，以及四个入口保留原有后处理。

local arbiter = require("lib.arbiter")
local behavior_arbiter = require("lib.behavior_arbiter")
local gate = require("lib.behavior_session")
local plugin = require("lib.plugin")

local ROOT = "tmp/bot-behavior-arbiter-test"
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
        local batch, next_seq = {}, bus.cursor
        for _, event in ipairs(bus.events) do
            if event.seq > bus.cursor then
                batch[#batch + 1] = {
                    seq = event.seq,
                    topic = event.topic,
                    level = event.level,
                    source = event.source,
                    value = event.value,
                    published_ms = event.published_ms,
                }
                next_seq = event.seq
                if #batch >= 32 then break end
            end
        end
        bus.cursor = next_seq
        return {events = batch, next = next_seq}
    end
    function bus.count(topic)
        local total = 0
        for _, event in ipairs(bus.events) do
            if event.topic == topic then total = total + 1 end
        end
        return total
    end
    function bus.last(topic)
        for index = #bus.events, 1, -1 do
            if bus.events[index].topic == topic then return bus.events[index] end
        end
    end
    return bus
end

local function count_decision(bus, topic, request_id)
    local total = 0
    for _, event in ipairs(bus.events) do
        if event.topic == topic and (request_id == nil or event.value.request_id == request_id) then
            total = total + 1
        end
    end
    return total
end

local function new_context(bus, options)
    options = options or {}
    local goal = options.goal or {
        kind = "hunt", status = "ready", generation = 1, scene_generation = 2,
        executor_session_id = "worker", controller_session_id = "main", character_id = 7,
    }
    local fact = {session_id = "resident-primary-goal", value = goal}
    local stops = 0
    local context = {
        tick = {
            time = 0, index = 0, script_id = "worker", scene_generation = goal.scene_generation,
            session_status = function() return {status = "running", control_released = true} end,
        },
        state = {bot_root = options.root or (ROOT .. "/default"), gate = {}, entry_gate = {}},
        events = bus,
        game = {
            character = {id = goal.character_id, hp = 100},
            player = {stop = function(scope)
                assert(scope == "owned")
                stops = stops + 1
                return true
            end},
            world = {ready = true, map_id = 100, scene_generation = goal.scene_generation},
        },
        shared = {
            read = function(topic)
                if topic == "bot.primary_goal" then return fact end
                if topic == "bot.behavior_retire" then return options.retire end
                return nil
            end,
            publish = function() return true end,
        },
    }
    return context, goal, fact, function() return stops end
end

-- 行为侧：真实 plugin.run + 真实 behavior_session 门禁 + 可控假 run。
local function new_behavior(bus, kind, options)
    options = options or {}
    local context, goal, _, stops = new_context(bus, options)
    local runs, exits = 0, 0
    local function tick(context)
        return gate.step(context, context.state.gate, kind, context.tick.scene_generation, function()
            runs = runs + 1
            return kind .. "_run"
        end, function()
            exits = exits + 1
        end)
    end
    local spec = behavior_arbiter.spec(kind, options.slots or {"move", "skill", "pickup"},
        options.score or 0.6, tick)
    return {
        context = context, goal = goal, spec = spec,
        runs = function() return runs end,
        exits = function() return exits end,
        stops = stops,
    }
end

local function new_controller(bus)
    return {tick = {index = 0, time = 0}, state = {}, events = bus}
end

-- 一次行为 tick + 主控仲裁；inject 在行为 poll/publish 之后、主控 poll 之前注入事件。
local function round(behavior, controller, seconds, inject)
    local step = seconds or 1
    behavior.context.tick.time = behavior.context.tick.time + step
    behavior.context.tick.index = behavior.context.tick.index + 1
    controller.tick.time = behavior.context.tick.time
    controller.tick.index = behavior.context.tick.index
    local active, status = plugin.run(behavior.context, behavior.spec)
    if inject then inject() end
    local ok, result, reason = arbiter.step(controller)
    assert(ok == true, "arbiter step must not fail: " .. tostring(result) .. " " .. tostring(reason))
    return active, status
end

-- 1) 行为未获授权：不下发动作，只发布 normal 意图；grant 后下一 tick 才执行。
local bus = new_bus()
local behavior = new_behavior(bus, "hunt")
local controller = new_controller(bus)
local active, status = round(behavior, controller)
assert(active == true and status == "waiting", "behavior must wait for the controller lease")
assert(behavior.runs() == 0, "unauthorized behavior must not submit actions")
assert(bus.count("intent.normal") == 0, "the first tick only arms the gate")

round(behavior, controller)
local intent = bus.last("intent.normal")
assert(intent ~= nil, "behavior must publish a normal intent once authorized")
assert(intent.value.plugin == "behavior:hunt" and intent.value.intent == "hunt",
    "behavior intent must identify its owner and kind")
assert(intent.value.level == "normal", "behavior intent must use the normal level")
assert(intent.value.slots == "move,skill,pickup", "behavior slots must be a comma separated string")
assert(intent.value.ttl_ms == 60000, "behavior lease must declare the 60s ttl")
local request_id = intent.value.request_id
assert(type(request_id) == "string" and #request_id <= 128 and request_id:match("^[%w_.:%-]+$") ~= nil,
    "behavior request_id must be a stable legal id")
assert(request_id == behavior_arbiter.request_id("hunt", 1, "worker"),
    "request_id must derive from kind, generation and session")
assert(behavior.runs() == 0, "grant is only observed on the next behavior tick")

active, status = round(behavior, controller)
assert(active == true and status == "hunt_run" and behavior.runs() == 1,
    "behavior must run after the grant reaches its session")
local holder = controller.state.arbiter.holder
assert(holder and holder.request_id == request_id, "controller must hold the behavior lease")
assert(holder.expires_at == 63, "1s renewal must refresh the 60s holder lease")
assert(count_decision(bus, "decision.grant", request_id) == 1, "renewal must not republish a grant")
assert(controller.state.arbiter.stats.renewed >= 1, "renewal must be counted by the controller")

-- 2) survival 紧急 {item} 与行为槽不相交：不抢占 holder，行为继续执行。
round(behavior, controller, 1, function()
    bus.publish("intent.urgent", {
        plugin = "survival", request_id = "survival:u1", intent = "sustain", level = "urgent",
        score = 100, slots = "item", ttl_ms = 5000,
    })
end)
assert(count_decision(bus, "decision.preempt") == 0,
    "disjoint urgent item slots must not preempt the behavior holder")
assert(controller.state.arbiter.holder.request_id == request_id, "behavior lease survives urgent item")
assert(controller.state.arbiter.urgent and controller.state.arbiter.urgent.request_id == "survival:u1",
    "urgent item window coexists with the behavior lease")
assert(behavior.runs() == 2, "behavior keeps submitting actions while urgent item coexists")

round(behavior, controller, 1, function()
    bus.publish("intent.release", {request_id = "survival:u1"})
end)
assert(controller.state.arbiter.urgent == nil, "urgent release ends only the urgent window")
assert(controller.state.arbiter.holder.request_id == request_id,
    "urgent release must not touch the behavior lease")
assert(behavior.runs() == 3)

-- 3) goal 撤销：行为发布 intent.release，主控释放 holder，run 不再调用。
behavior.goal.status = "waiting_release"
active, status = round(behavior, controller)
assert(active == false and status == "revoked", "goal revoke must stop the behavior")
assert(behavior.runs() == 3, "revoked behavior must not run")
assert(behavior.stops() == 1, "goal revoke must release the behavior inputs")
local released = bus.last("intent.release")
assert(released and released.value.request_id == request_id, "behavior must release its own lease")
assert(controller.state.arbiter.holder == nil, "controller must drop the released holder")
assert(count_decision(bus, "decision.release", request_id) == 1,
    "controller must publish the release decision")

-- 4) generation 变化换租约 id：新 generation 重新申请并恢复执行。
behavior.goal.status, behavior.goal.generation = "ready", 2
round(behavior, controller)
assert(behavior.runs() == 3, "a new generation must wait for a fresh grant")
round(behavior, controller)
local next_intent = bus.last("intent.normal")
assert(next_intent ~= nil and next_intent.value.request_id ~= request_id,
    "a new generation must use a new request_id")
assert(next_intent.value.request_id == behavior_arbiter.request_id("hunt", 2, "worker"),
    "request_id must change with the target generation")
local second_id = next_intent.value.request_id
round(behavior, controller)
assert(behavior.runs() == 4, "behavior must resume after the new generation grant")
assert(controller.state.arbiter.holder.request_id == second_id)

-- 5) behavior_arbiter=0 回退：不发布意图，首个 tick 直接执行旧路径。
local fallback_root = ROOT .. "/fallback"
os.execute("mkdir -p " .. fallback_root)
local config = assert(io.open(fallback_root .. "/config.conf", "w"))
config:write("behavior_arbiter=0\n")
config:close()
local fallback_bus = new_bus()
local fallback = new_behavior(fallback_bus, "hunt", {root = fallback_root})
local fallback_controller = new_controller(fallback_bus)
active, status = round(fallback, fallback_controller)
assert(active == true and status == "hunt_run" and fallback.runs() == 1,
    "behavior_arbiter=0 must run the legacy path on the first tick")
assert(fallback_bus.count("intent.normal") == 0, "fallback must not publish intents")
assert(fallback.context.state.behavior_arbiter.enabled == false, "fallback must cache the disabled switch")

-- 6) 没有事件总线的旧路径：直接执行，不要求仲裁。
local legacy = new_behavior(nil, "idle", {goal = {
    kind = "idle", status = "ready", generation = 1, scene_generation = 2,
    executor_session_id = "worker", controller_session_id = "main", character_id = 7,
}})
active, status = plugin.run(legacy.context, legacy.spec)
assert(active == true and status == "idle_run" and legacy.runs() == 1,
    "missing event bus must keep the legacy direct path")

-- 7) 四个入口由 lib.plugin.run 包装：等待、意图参数与入口 tick 结果都保留。
local saved_main = _G.main
local entries = {
    {kind = "idle", path = "bot/idle_resident.lua", slots = "move,skill,pickup", score = 0.5},
    {kind = "navigate", path = "bot/navigate_resident.lua", slots = "move", score = 0.8},
    {kind = "follow", path = "bot/follow_resident.lua", slots = "move,skill,pickup", score = 0.7},
    {kind = "hunt", path = "bot/hunt_resident.lua", slots = "move,skill,pickup", score = 0.6},
}
local function load_entry(entry, runs)
    local resident = {main = function(ctx)
        return gate.step(ctx, ctx.state.entry_gate, entry.kind, ctx.tick.scene_generation, function()
            runs.count = runs.count + 1
            return "entry_run"
        end, function() end)
    end}
    local saved = package.loaded["lib." .. entry.kind .. "_resident"]
    package.loaded["lib." .. entry.kind .. "_resident"] = resident
    local chunk = assert(loadfile(entry.path))
    chunk()
    return _G.main, saved
end
for _, entry in ipairs(entries) do
    local entry_bus = new_bus()
    local context = new_context(entry_bus, {goal = {
        kind = entry.kind, status = "ready", generation = 1, scene_generation = 2,
        executor_session_id = "worker", controller_session_id = "main", character_id = 7,
    }})
    local runs = {count = 0}
    local main, saved = load_entry(entry, runs)
    local entry_active, entry_status = main(context)
    assert(entry_active == true and entry_status == "waiting" and runs.count == 0,
        entry.kind .. " entry must wait for the grant")
    main(context)
    local published = entry_bus.last("intent.normal")
    assert(published ~= nil and published.value.plugin == "behavior:" .. entry.kind,
        entry.kind .. " entry must publish through lib.plugin.run")
    assert(published.value.intent == entry.kind and published.value.slots == entry.slots,
        entry.kind .. " entry must declare its slots")
    assert(published.value.score == entry.score, entry.kind .. " entry must declare its score")
    entry_bus.publish("decision.grant", {
        plugin = "behavior:" .. entry.kind, request_id = published.value.request_id,
        intent = entry.kind, level = "normal", reason = "grant", score = entry.score,
        slots = entry.slots,
    })
    context.tick.time = context.tick.time + 1
    context.tick.index = context.tick.index + 1
    entry_active, entry_status = main(context)
    assert(entry_active == true and entry_status == "entry_run" and runs.count == 1,
        entry.kind .. " entry must run its tick after the grant")
    package.loaded["lib." .. entry.kind .. "_resident"] = saved
    _G.main = saved_main
end

-- 8) idle 入口的 supply_handoff done 判断保留：目标切 supply 且已放键。
-- navigate 在 R1e-2 改为按 bot.navigate_request 自主激活，不再读取 goal 交接；
-- 其请求撤销/结果发布由 test_navigate_resident 覆盖。
for _, kind in ipairs({"idle"}) do
    local entry_bus = new_bus()
    local context, goal = new_context(entry_bus, {
        retire = {session_id = "main", value = {[kind] = "worker"}},
        goal = {
            kind = kind, status = "ready", generation = 1, scene_generation = 2,
            executor_session_id = "worker", controller_session_id = "main", character_id = 7,
        },
    })
    local runs, exits = 0, 0
    local saved = package.loaded["lib." .. kind .. "_resident"]
    package.loaded["lib." .. kind .. "_resident"] = {main = function(ctx)
        return gate.step(ctx, ctx.state.entry_gate, kind, ctx.tick.scene_generation, function()
            runs = runs + 1
            return "entry_run"
        end, function()
            exits = exits + 1
        end)
    end}
    local chunk = assert(loadfile("bot/" .. kind .. "_resident.lua"))
    chunk()
    local main = _G.main
    main(context)
    main(context)
    local published = entry_bus.last("intent.normal")
    assert(published ~= nil, kind .. " entry must request its lease through plugin.run")
    entry_bus.publish("decision.grant", {
        plugin = "behavior:" .. kind, request_id = published.value.request_id, intent = kind,
        level = "normal", reason = "grant", score = published.value.score, slots = published.value.slots,
    })
    context.tick.time = context.tick.time + 1
    context.tick.index = context.tick.index + 1
    main(context)
    assert(runs == 1, kind .. " entry must run its resident tick after the grant")
    goal.kind = "supply"
    context.tick.time = context.tick.time + 1
    context.tick.index = context.tick.index + 1
    local active, status = main(context)
    assert(active == "done" and status == "supply_handoff",
        kind .. " entry must keep the supply handoff done projection")
    assert(exits == 1, kind .. " entry revoke must dispose its stage")
    assert(entry_bus.last("intent.release") ~= nil, kind .. " done handoff must release the behavior lease")
    package.loaded["lib." .. kind .. "_resident"] = saved
    _G.main = saved_main
end

-- 10) 错过 decision.grant 的自恢复：5 秒授权等待超时后撤回旧租约并换新 id 重新申请。
local recovery_bus = new_bus()
local recovery_behavior = new_behavior(recovery_bus, "hunt")
local recovery_controller = new_controller(recovery_bus)
round(recovery_behavior, recovery_controller) -- 武装门禁
round(recovery_behavior, recovery_controller) -- 发布意图，主控授予并持有
local recovery_intent = recovery_bus.last("intent.normal")
local stale_id = recovery_intent.value.request_id
assert(recovery_controller.state.arbiter.holder and recovery_controller.state.arbiter.holder.request_id == stale_id,
    "controller must hold the behavior lease")
recovery_bus.cursor = recovery_bus.next_seq -- 模拟本会话错过 grant 事件
for _ = 1, 3 do round(recovery_behavior, recovery_controller) end -- 等待窗口未满，续租维持旧租约
assert(recovery_behavior.runs() == 0, "missed decision.grant must not execute actions")
assert(recovery_controller.state.arbiter.holder and recovery_controller.state.arbiter.holder.request_id == stale_id,
    "renewal keeps the stale lease while the grant is unobserved")
round(recovery_behavior, recovery_controller) -- 第 5 秒：授权等待超时，撤回旧租约
assert(recovery_behavior.context.state.behavior_arbiter.request_id == nil,
    "grant wait timeout must revoke the stale lease id")
assert(recovery_controller.state.arbiter.holder == nil, "controller must release the stale lease")
round(recovery_behavior, recovery_controller) -- 换新 request_id
round(recovery_behavior, recovery_controller) -- 发布新意图，主控授予
local fresh_intent = recovery_bus.last("intent.normal")
assert(fresh_intent and fresh_intent.value.request_id ~= stale_id, "recovery must request a fresh lease")
assert(recovery_controller.state.arbiter.holder
        and recovery_controller.state.arbiter.holder.request_id == fresh_intent.value.request_id,
    "controller must grant the fresh lease")
round(recovery_behavior, recovery_controller) -- 行为收到新 grant 后恢复执行
assert(recovery_behavior.runs() >= 1, "behavior must resume after the grant wait recovery")

-- 9) request_id 片段只含合法字符并有长度上限（Runtime 会话 ID 不做假设）。
local hostile = behavior_arbiter.request_id("hunt", 3, string.rep("bad id/$", 40))
assert(#hostile <= 128 and hostile:match("^[%w_.:%-]+$") ~= nil, "request_id must sanitize session ids")

os.execute("rm -rf " .. ROOT)
print("behavior arbitration tests passed")
