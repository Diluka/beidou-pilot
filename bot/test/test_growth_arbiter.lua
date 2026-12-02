package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.2b 成长事务（equipment/ap/sp）租约门禁契约测试。
-- 用真实 lib.arbiter 模拟主控、假事件总线模拟 Runtime（publish 处拒绝非标量
-- payload），三个入口走真实 lib.plugin.run + lib.growth_resident + lib.growth_arbiter，
-- worker 模块用可控 stub 记录“最终事务提交”次数，验证：admission 窗口有效但未
-- 授权时不提交、grant 后下一 tick 才提交、1s 同 request_id 续租、紧急 item 槽与
-- 装备槽不相交可共存、窗口撤销释放、5 秒授权等待自恢复、resolving receipt 不受
-- 门禁阻塞、growth_arbiter=0 与无事件总线回退旧路径。

local arbiter = require("lib.arbiter")
local growth_arbiter = require("lib.growth_arbiter")
local plugin = require("lib.plugin")
local ap = require("lib.ap_guard")
local sp = require("lib.skill_allocator")
local equipment = require("lib.equipment")
local state_module = require("lib.state")

local ROOT = "tmp/bot-growth-arbiter-test"
os.execute("rm -rf " .. ROOT .. " && mkdir -p " .. ROOT)
local old_bot_root = state_module.bot_root

local SLOTS = {equipment = {"equip", "move"}, ap = {"auto_ap"}, sp = {"skill_up"}}
local SLOTS_TEXT = {equipment = "equip,move", ap = "auto_ap", sp = "skill_up"}

-- worker 模块 stub：只统计“最终事务提交”，不进入真实状态机。
local worker_state = {}
local saved = {
    equipment = {step = equipment.step, wants = equipment.wants},
    ap = {step = ap.step, wants = ap.wants},
    sp = {step = sp.step, wants = sp.wants},
}
local function reset_worker(name, options)
    options = options or {}
    worker_state[name] = {
        steps = 0,
        status = options.status or "claiming",
        blocking = options.blocking == true,
    }
end
do
    local modules = {equipment = equipment, ap = ap, sp = sp}
    for name, module in pairs(modules) do
        module.wants = function() return true end
        module.step = function()
            local state = worker_state[name]
            state.steps = state.steps + 1
            return {status = state.status, reason = "worker_step", block_dynamic = state.blocking}
        end
    end
end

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
    function bus.count(topic, request_id)
        local total = 0
        for _, event in ipairs(bus.events) do
            if event.topic == topic and (request_id == nil or event.value.request_id == request_id) then
                total = total + 1
            end
        end
        return total
    end
    function bus.last(topic)
        for index = #bus.events, 1, -1 do
            if bus.events[index].topic == topic then return bus.events[index] end
        end
    end
    function bus.inject(topic, value)
        return bus.publish(topic, value)
    end
    return bus
end

-- 三个入口本身由 lib.plugin.run 包装；测试加载真实入口文件，保留 gear/预算头。
local function load_entry(name)
    local saved_main = _G.main
    local chunk = assert(loadfile("bot/" .. name .. "_resident.lua"))
    chunk()
    local entry = _G.main
    _G.main = saved_main
    return entry
end

local sequence = 0
local function new_worker(name, options)
    options = options or {}
    sequence = sequence + 1
    reset_worker(name, options)
    local root = options.root or (ROOT .. "/" .. name .. "-" .. sequence)
    os.execute("mkdir -p " .. root)
    if options.config then
        local file = assert(io.open(root .. "/config.conf", "w"))
        file:write(options.config)
        file:close()
    end
    local window = options.window or "controller:30"
    local goal = {
        kind = "idle", status = "ready", generation = 9, character_id = 7,
        executor_session_id = "controller", controller_session_id = "controller",
        growth_window = window, scene_generation = 5,
    }
    local facts = {
        ["bot.primary_goal"] = {session_id = "resident-primary-goal", value = goal},
    }
    if options.admission ~= false then
        facts["bot.growth_admission"] = {session_id = "controller", value = {
            worker = name, window = window, generation = 9, session_id = "this-" .. name,
            scene_generation = 5,
        }}
    end
    local report
    local stops = 0
    local context = {
        tick = {
            time = 0, index = 0, script_id = "this-" .. name, scene_generation = 5,
            session_status = function() return {status = "running", control_released = true} end,
        },
        state = {bot_root = root},
        events = options.events,
        game = {
            character = {id = 7, hp = 100, max_hp = 100, mp = 100, max_mp = 100},
            world = {ready = true, map_id = 100, scene_generation = 5},
            inventory = {},
            player = {
                stop = function(scope)
                    assert(scope == "owned")
                    stops = stops + 1
                    return true
                end,
                status = function() return {slots = {item = {}, transaction = {}}, held = {}} end,
            },
        },
        shared = {
            read = function(topic) return facts[topic] end,
            publish = function(topic, value)
                assert(topic == "bot.growth." .. name)
                report = value
                return true
            end,
        },
    }
    if options.resolving then
        assert(name == "ap")
        context.state.ap_guard = {unknown = {}}
    end
    if options.mover then context.state.equipment_runtime = {mover = {}} end
    return {
        name = name,
        context = context,
        facts = facts,
        goal = goal,
        root = root,
        window = window,
        main = load_entry(name),
        stops = function() return stops end,
        report = function() return report end,
        steps = function() return worker_state[name].steps end,
    }
end

local function new_controller(bus)
    return {tick = {index = 0, time = 0}, state = {}, events = bus}
end

-- 一次 worker tick + 主控仲裁；inject 在 worker poll/publish 之后、主控 poll 之前注入。
local function round(worker, controller, seconds, inject)
    local step = seconds or 1
    worker.context.tick.time = worker.context.tick.time + step
    worker.context.tick.index = worker.context.tick.index + 1
    controller.tick.time = worker.context.tick.time
    controller.tick.index = worker.context.tick.index
    local result = worker.main(worker.context)
    if inject then inject() end
    local ok, reason = arbiter.step(controller)
    assert(ok == true, "arbiter step must not fail: " .. tostring(reason))
    return result
end

-- 1) 三个入口保留 gear/预算头，意图声明 exclusive normal 排他槽；admission 窗口
--    有效但未授权时不提交事务，观察到 grant 的下一 tick 才提交，结束后释放租约。
for _, name in ipairs({"equipment", "ap", "sp"}) do
    local file = assert(io.open("bot/" .. name .. "_resident.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find("@tick.gear 1", 1, true) and source:find("@tick.budget_ms 250", 1, true),
        name .. " entry must keep its 10Hz gear and 250ms budget")

    local bus = new_bus()
    local worker = new_worker(name, {events = bus})
    local controller = new_controller(bus)
    local first = round(worker, controller)
    assert(first.status == "claiming" and first.reason == "arbiter_pending" and first.blocking == true,
        name .. " must claim the arbitration lease before submitting")
    assert(first.window == worker.window and worker.steps() == 0)
    assert(bus.count("intent.normal") == 0, name .. " only arms the gate on the first tick")

    local second = round(worker, controller)
    assert(second.reason == "arbiter_pending" and worker.steps() == 0,
        name .. " must not submit while the lease is ungranted")
    local intent = assert(bus.last("intent.normal"))
    assert(intent.value.plugin == "growth:" .. name and intent.value.intent == "growth")
    assert(intent.value.level == "normal" and intent.value.exclusive == true)
    assert(intent.value.slots == SLOTS_TEXT[name], name .. " intent must declare its action slots")
    assert(intent.value.ttl_ms == 10000 and intent.value.score == 0.9)
    local request_id = intent.value.request_id
    assert(type(request_id) == "string" and #request_id <= 128
        and request_id:match("^[%w_.:%-]+$") ~= nil, name .. " request_id must be a legal stable id")
    assert(request_id == growth_arbiter.request_id(name, worker.window, "this-" .. name),
        name .. " request_id must derive from worker, window and session")
    assert(bus.count("decision.grant", request_id) == 1)
    assert(worker.steps() == 0, name .. " grant is only observed on the next worker tick")

    local third = round(worker, controller)
    assert(third.reason == "worker_step" and worker.steps() == 1,
        name .. " must submit on the tick after the grant")
    assert(third.blocking == false and worker.context.state.finished_growth_window == worker.window)
    assert(bus.last("intent.normal").value.request_id == request_id,
        name .. " must renew with the same request_id")

    round(worker, controller)
    assert(worker.steps() == 1, name .. " must stop after the admitted transaction finishes")
    local released = bus.last("intent.release")
    assert(released and released.value.request_id == request_id, name .. " must release its lease")
    assert(controller.state.arbiter.holder == nil, name .. " holder must be released with the window")
end

-- 2) equipment 等待授权期间释放本会话持有的移动输入并中断换装状态机。
do
    local bus = new_bus()
    local worker = new_worker("equipment", {events = bus, mover = true})
    local controller = new_controller(bus)
    local report = round(worker, controller)
    assert(report.reason == "arbiter_pending" and report.blocking == true)
    assert(worker.stops() == 1, "waiting equipment must release its owned movement input")
    assert(worker.context.state.equipment_runtime.mover == nil,
        "waiting equipment must interrupt its mover")
    assert(worker.steps() == 0)
end

-- 3) 续租：持有期间 1s 重发同 request_id 刷新主控 TTL、不重复 grant；
--    survival 紧急 {item} 与 equipment {equip,move} 槽不相交，不抢占可共存。
do
    local bus = new_bus()
    local worker = new_worker("equipment", {events = bus, blocking = true})
    local controller = new_controller(bus)
    round(worker, controller) -- 武装门禁
    round(worker, controller) -- 发布意图，主控授予
    local request_id = bus.last("intent.normal").value.request_id
    assert(controller.state.arbiter.holder
        and controller.state.arbiter.holder.request_id == request_id)
    assert(controller.state.arbiter.holder.expires_at == 12)
    round(worker, controller)
    assert(worker.steps() == 1, "the granted worker keeps running its blocking transaction")
    assert(controller.state.arbiter.holder
        and controller.state.arbiter.holder.request_id == request_id,
        "renewal must keep the same holder")
    assert(controller.state.arbiter.holder.expires_at == 13,
        "1s renewal must refresh the lease TTL")
    assert(bus.count("decision.grant", request_id) == 1, "renewal must not republish a grant")
    assert(controller.state.arbiter.stats.renewed >= 1, "renewal must be counted by the controller")

    round(worker, controller, 1, function()
        bus.inject("intent.urgent", {
            plugin = "survival", request_id = "survival:u1", intent = "sustain", level = "urgent",
            score = 100, slots = "item", ttl_ms = 5000,
        })
    end)
    assert(bus.count("decision.preempt") == 0,
        "disjoint urgent item slots must not preempt the growth holder")
    assert(controller.state.arbiter.holder
        and controller.state.arbiter.holder.request_id == request_id,
        "the growth lease survives the urgent item window")
    assert(controller.state.arbiter.urgent
        and controller.state.arbiter.urgent.request_id == "survival:u1",
        "the urgent item window coexists with the growth lease")
    assert(worker.steps() == 2, "the growth worker keeps committing while urgent item coexists")

    round(worker, controller, 1, function()
        bus.inject("intent.release", {request_id = "survival:u1"})
    end)
    assert(controller.state.arbiter.urgent == nil, "urgent release ends only the urgent window")
    assert(controller.state.arbiter.holder
        and controller.state.arbiter.holder.request_id == request_id)
    assert(worker.steps() == 3)
end

-- 4) 窗口撤销：即使 decision.grant 已到达也发 intent.release、释放 holder、不提交；
--    新窗口换 request_id 重新授权后恢复提交。
do
    local bus = new_bus()
    local worker = new_worker("equipment", {events = bus})
    local controller = new_controller(bus)
    round(worker, controller)
    round(worker, controller)
    local first_id = bus.last("intent.normal").value.request_id
    local grant = worker.facts["bot.growth_admission"].value
    assert(controller.state.arbiter.holder
        and controller.state.arbiter.holder.request_id == first_id)

    worker.facts["bot.growth_admission"] = nil
    local revoked = round(worker, controller)
    assert(revoked.window == nil and revoked.blocking == false)
    assert(worker.steps() == 0, "a revoked admission window must never submit")
    assert(bus.count("decision.release", first_id) == 1,
        "the revoked window must release its lease")
    assert(controller.state.arbiter.holder == nil, "controller must drop the released holder")
    assert(worker.context.state.growth_arbiter.request_id == nil)

    local next_window = "controller:31"
    grant.window = next_window
    worker.goal.growth_window = next_window
    worker.facts["bot.growth_admission"] = {session_id = "controller", value = grant}
    local claiming = round(worker, controller)
    assert(claiming.reason == "arbiter_pending" and worker.steps() == 0,
        "a new window must wait for a fresh grant")
    local next_id = worker.context.state.growth_arbiter.request_id
    assert(next_id == growth_arbiter.request_id("equipment", next_window, "this-equipment"))
    assert(next_id ~= first_id, "a new window must use a new request_id")
    round(worker, controller)
    assert(controller.state.arbiter.holder
        and controller.state.arbiter.holder.request_id == next_id,
        "controller must grant the fresh window lease")
    assert(worker.steps() == 0)
    round(worker, controller)
    assert(worker.steps() == 1, "the worker must resume after the new window grant")
end

-- 5) 错过 decision.grant：5 秒未授权时撤回旧租约、递增 epoch 换新 request_id 重新
--    申请并记 growth/arbiter_recover，随后恢复提交。
do
    local bus = new_bus()
    local worker = new_worker("ap", {events = bus})
    local controller = new_controller(bus)
    round(worker, controller) -- 武装
    round(worker, controller) -- 发布意图，主控授予
    local stale_id = bus.last("intent.normal").value.request_id
    assert(controller.state.arbiter.holder
        and controller.state.arbiter.holder.request_id == stale_id)
    bus.cursor = bus.next_seq -- 模拟本会话错过 decision.grant
    round(worker, controller)
    round(worker, controller)
    round(worker, controller)
    assert(worker.steps() == 0, "a missed grant must not submit transactions")
    assert(worker.context.state.growth_arbiter.request_id == stale_id,
        "renewal keeps the stale lease while the grant is unobserved")
    local recovered = round(worker, controller) -- 第 5 秒：授权等待超时
    assert(recovered.reason == "arbiter_pending")
    local fresh_id = worker.context.state.growth_arbiter.request_id
    assert(fresh_id == growth_arbiter.request_id("ap", worker.window, "this-ap", 1),
        "grant wait timeout must request a fresh epoch lease")
    assert(fresh_id ~= stale_id and worker.context.state.growth_arbiter.epoch == 1)
    assert(worker.steps() == 0)
    assert(controller.state.arbiter.holder == nil,
        "the stale lease must be released with the recovery")
    round(worker, controller)
    assert(bus.count("decision.grant", fresh_id) == 1, "controller must grant the fresh lease")
    assert(controller.state.arbiter.holder
        and controller.state.arbiter.holder.request_id == fresh_id)
    round(worker, controller)
    assert(worker.steps() == 1, "the worker must resume after the grant wait recovery")
    local file = io.open(worker.root .. "/events.jsonl", "r")
    local events = file and file:read("*a") or ""
    if file then file:close() end
    assert(events:find("growth/arbiter_recover", 1, true) ~= nil,
        "grant wait recovery must be recorded as growth/arbiter_recover")
end

-- 6) resolving receipt（pending/unknown）不受租约门禁阻塞：窗口有效且未授权时仍继续
--    观察原状态机，保持旧语义，不返回 arbiter_pending。
do
    local bus = new_bus()
    local worker = new_worker("ap", {events = bus, resolving = true, status = "unknown", blocking = true})
    local controller = new_controller(bus)
    local report = round(worker, controller)
    assert(report.reason == "worker_step" and report.status == "unknown" and report.blocking == true,
        "resolving receipts must not be gated by the lease")
    assert(worker.steps() == 1, "resolving receipts keep observing without a grant")
    assert(growth_arbiter.pending(worker.context) == true,
        "the lease may still be pending while resolving")
end

-- 7) 回退：growth_arbiter=0 或无 context.events 时首 tick 直接提交旧路径，不发意图。
do
    local bus = new_bus()
    local worker = new_worker("ap", {events = bus, config = "growth_arbiter=0\n"})
    local controller = new_controller(bus)
    local report = round(worker, controller)
    assert(report.reason == "worker_step" and worker.steps() == 1,
        "growth_arbiter=0 must run the legacy path on the first tick")
    assert(bus.count("intent.normal") == 0, "fallback must not publish intents")
    assert(worker.context.state.growth_arbiter.enabled == false,
        "fallback must cache the disabled switch")
end
do
    local worker = new_worker("ap", {events = nil})
    local report = worker.main(worker.context)
    assert(report.reason == "worker_step" and worker.steps() == 1,
        "missing event bus must keep the legacy direct path")
    assert(worker.context.state.growth_arbiter.enabled == false,
        "missing event bus must disable the gate")
end

-- 8) request_id 片段只含合法字符并有长度上限（Runtime 会话 ID 不做假设）。
local hostile = growth_arbiter.request_id("equipment", "window with spaces/" .. string.rep("x", 200),
    "bad id/$")
assert(#hostile <= 128 and hostile:match("^[%w_.:%-]+$") ~= nil, "request_id must sanitize its parts")

-- 9) retiring 交接保留两个返回值：Runtime 用 main 的 return_value/return_reason
--    判断补给交接，plugin 包装后仍须投影 "done","supply_handoff"。
do
    local bus = new_bus()
    local worker = new_worker("ap", {events = bus, admission = false})
    worker.facts["bot.primary_goal"] = {session_id = "resident-primary-goal", value = {
        kind = "supply", status = "ready", generation = 9, character_id = 7,
        executor_session_id = "controller", controller_session_id = "controller",
        growth_window = nil, scene_generation = 5,
    }}
    worker.facts["bot.growth_retire"] = {session_id = "controller", value = {ap = "this-ap"}}
    local value, reason = worker.main(worker.context)
    assert(value == "done" and reason == "supply_handoff",
        "the plugin wrapper must preserve the retiring return reason")
    assert(worker.steps() == 0, "a retiring worker must not submit")
end

-- 10) 控制器集成：claiming 报告 blocking=true 时 growth_admission 保留 claim；
--     事务结束后 blocking=false 才撤销，避免授权等待被当成事务已完成。
do
    local admission = require("lib.growth_admission")
    local published
    local facts = {
        ["bot.primary_goal"] = {session_id = "resident-primary-goal", value = {
            kind = "idle", status = "ready", growth_window = "main:1", generation = 1,
            executor_session_id = "main", controller_session_id = "main", character_id = 7,
            scene_generation = 5,
        }},
        ["bot.growth.ap"] = {session_id = "side-ap", value = {
            window = "main:1", blocking = true, demand = true, character_id = 7, scene_generation = 5,
        }},
    }
    local ctx = {
        growth_sessions = {ap = "side-ap"},
        state = {
            bot = {config = {resident_ap_enabled = 1}},
            growth_lane = {claim = {
                worker = "ap", session_id = "side-ap", window = "main:1",
                scene_generation = 5, generation = 1,
            }, deadline = 5},
        },
        tick = {script_id = "main", time = 0, scene_generation = 5,
            session_status = function() return {status = "running", control_released = true} end},
        game = {player = {status = function() return {held = {}, slots = {transaction = {}}} end}},
        shared = {
            read = function(topic) return facts[topic] end,
            publish = function(topic, value)
                assert(topic == "bot.growth_admission")
                published = value
                facts[topic] = {session_id = "main", value = value}
                return true
            end,
        },
    }
    local world = {ready = true, character = {id = 7, hp = 10}}
    assert(admission.step(ctx, world) == true)
    assert(published ~= false, "a blocking claiming report must keep the controller claim")
    facts["bot.growth.ap"].value.blocking = false
    assert(admission.step(ctx, world) == true and published == false,
        "a finished report must revoke the controller claim")
end

equipment.step, equipment.wants = saved.equipment.step, saved.equipment.wants
ap.step, ap.wants = saved.ap.step, saved.ap.wants
sp.step, sp.wants = saved.sp.step, saved.sp.wants
state_module.bot_root = old_bot_root
os.execute("rm -rf " .. ROOT)
print("growth arbitration tests passed")
