package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.2c 动作单写者切片 1 契约测试：survival 的 item 槽动作改由主控代理提交。
-- 假总线 publish 处拒绝非标量 value（与 Runtime 一致）；survival 会话与主控会话
-- 共享总线，主控用真实 lib.arbiter + 真实 lib.action_executor，验证完整链路、
-- 租约失效、release 免租约、非法请求、回退开关、发布失败/主控缺席降级与结果审计。

local arbiter = require("lib.arbiter")
local shadow = require("lib.shadow_arbiter")
local action_client = require("lib.action_client")
local action_executor = require("lib.action_executor")
local survival = require("lib.survival")

local ROOT = "tmp/bot-action-proxy-test"
os.execute("rm -rf " .. ROOT)
os.execute("mkdir -p " .. ROOT)

local function new_bus()
    local bus = {events = {}, cursor = 0, next_seq = 0, reject_topics = {}}
    function bus.publish(topic, value, options)
        -- 与真实 Runtime 一致：事件值只支持浅层标量，嵌套表会让发布失败。
        for key, field in pairs(value) do
            assert(type(field) == "boolean" or type(field) == "number" or type(field) == "string",
                "action payload field must be scalar: " .. tostring(key))
        end
        if bus.reject_topics[topic] then return nil, "event_bus_full" end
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
    function bus.count(topic, predicate)
        local total = 0
        for _, event in ipairs(bus.events) do
            if event.topic == topic and (predicate == nil or predicate(event.value)) then total = total + 1 end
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

local function count_calls(calls, value)
    local total = 0
    for _, call in ipairs(calls) do
        if call == value then total = total + 1 end
    end
    return total
end

local function count_text(text, needle)
    local total, index = 0, 1
    while true do
        local found = text:find(needle, index, true)
        if not found then return total end
        total = total + 1
        index = found + 1
    end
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
    file:write("hp_item=2000000\nmp_item=2000001\n" .. (extra or ""))
    file:close()
    return root
end

local function new_survival(bus, root, hp)
    local calls = {}
    local player = {
        use_item = function(id)
            calls[#calls + 1] = id == nil and "release" or id
            return true
        end,
        stop = function() return true end,
    }
    local context = {
        tick = {time = 0, index = 0, script_id = "survival-proxy-test"},
        state = {bot_root = root},
        events = bus,
        game = {
            character = {hp = hp or 50, max_hp = 100, mp = 40, max_mp = 100},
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

local function new_controller(bus, root)
    local calls = {}
    local player = {
        use_item = function(id)
            calls[#calls + 1] = id == nil and "release" or id
            return true
        end,
    }
    local context = {
        tick = {time = 0, index = 0},
        state = {bot_root = root},
        events = bus,
        game = {player = player},
    }
    arbiter.set_consumer(context, function(ctx, event)
        if shadow.consumer(ctx, event) then return true end
        return action_executor.consumer(ctx, event)
    end)
    return context, calls
end

-- 一次“生存 tick + 主控仲裁”往返：事件在生存 poll 之后、主控 poll 之前排队。
local function round(survival_context, controller, seconds)
    local step = seconds or 0.1
    survival_context.tick.time = survival_context.tick.time + step
    survival_context.tick.index = survival_context.tick.index + 1
    controller.tick.time = survival_context.tick.time
    controller.tick.index = survival_context.tick.index
    survival.step(survival_context)
    local ok, result, reason = arbiter.step(controller)
    assert(ok == true, "controller arbiter step must not fail: " .. tostring(result) .. " " .. tostring(reason))
    action_executor.flush(controller)
end

local function drive_to_use(survival_context, controller)
    for _ = 1, 4 do round(survival_context, controller) end
end

-- 0) 假总线与 Runtime 一致：嵌套 value 直接拒绝。
do
    local bus = new_bus()
    assert(pcall(bus.publish, "action.request", {nested = {}}) == false,
        "fake bus must reject non-scalar event values like Runtime")
end

-- 1) 完整链路：低血 -> urgent item 意图 -> 主控授予 -> survival 发 action.request
--    -> 主控校验租约后在自己的会话 use_item(2000000) 恰好一次 -> action.result
--    -> survival 收到；需求解除后 release_item 执行 use_item(nil)。
do
    local root = prepare_root("chain")
    local controller_root = ROOT .. "/chain-controller"
    os.execute("mkdir -p " .. controller_root)
    local bus = new_bus()
    local survival_context, survival_calls = new_survival(bus, root)
    local controller, controller_calls = new_controller(bus, controller_root)
    drive_to_use(survival_context, controller)

    assert(#survival_calls == 0, "proxied survival must never call player.use_item in its own session")
    assert(count_calls(controller_calls, 2000000) == 1,
        "controller must execute the HP potion exactly once for the proxied request")
    assert(bus.count("action.request") == 1, "survival must publish exactly one item request per use action")
    local request = bus.last("action.request").value
    assert(request.plugin == "survival" and request.slot == "item" and request.op == "use_item"
        and request.item == 2000000 and request.lease == survival_context.state.survival_arbiter.grant_request,
        "action.request must carry plugin/slot/op/item and the current grant lease")
    assert(#request.request_id <= 128 and request.request_id:match("^[%w_.:%-]+$") ~= nil
        and request.request_id:find("^action:survival:%d+:%d+$") ~= nil,
        "request_id must use the action:<plugin>:<tick>:<seq> format")

    local result = bus.last("action.result").value
    assert(result.plugin == "survival" and result.request_id == request.request_id
        and result.accepted == true and result.slot == "item" and result.op == "use_item",
        "controller must publish an accepted action.result for the executed request")
    assert(survival_context.state.survival_arbiter.last_action_result.accepted == true,
        "survival must receive and record the action result")
    local controller_log = event_log(controller_root)
    assert(count_text(controller_log, '"action/execute"') == 1
        and count_text(controller_log, '"item":2000000') == 1,
        "controller must audit the executed action through io events")

    survival_context.game.character.hp = 90
    round(survival_context, controller)
    round(survival_context, controller)
    assert(#survival_calls == 0, "release must also be proxied, not submitted locally")
    assert(count_calls(controller_calls, "release") == 1, "controller must execute the release exactly once")
    local release = bus.last("action.request").value
    assert(release.op == "release_item" and release.slot == "item" and release.item == nil,
        "need clearing must publish a release_item request without item")
    assert(survival_context.state.survival_arbiter.granted == false,
        "survival must drop the grant after the release round trip")
    round(survival_context, controller)
    assert(count_calls(controller_calls, 2000000) == 1 and count_calls(controller_calls, "release") == 1,
        "survival must not keep publishing item actions after the need clears")
end

-- 2) 让行抢占：grant 后主控 preempt，survival 只能经 action.request 放槽，
--    本会话不得本地调用 use_item(nil)。
do
    local root = prepare_root("preempt")
    local controller_root = ROOT .. "/preempt-controller"
    os.execute("mkdir -p " .. controller_root)
    local bus = new_bus()
    local survival_context, survival_calls = new_survival(bus, root)
    local controller, controller_calls = new_controller(bus, controller_root)
    drive_to_use(survival_context, controller)
    local request = bus.last("action.request").value
    bus.publish("decision.preempt", {
        plugin = "survival", request_id = request.lease, intent = "sustain",
        level = "urgent", reason = "external",
    })
    round(survival_context, controller)
    assert(#survival_calls == 0, "preempt must release through the proxy, not the survival session")
    assert(count_calls(controller_calls, "release") == 1, "preempt must release the proxied item slot exactly once")
    assert(survival_context.state.survival_arbiter.granted == false, "preempt must drop the local grant")
end

-- 3) 租约校验：未授予、lease 不匹配、过期都不执行且 accepted=false；匹配时执行。
do
    local bus = new_bus()
    local controller, controller_calls = new_controller(bus, ROOT .. "/lease-controller")
    local grant_id = "plugin:survival:1:1"
    bus.publish("intent.urgent", {
        plugin = "survival", request_id = grant_id, level = "urgent", intent = "sustain",
        score = 100, slots = "item", ttl_ms = 5000,
    })
    controller.tick.time, controller.tick.index = 1, 1
    local ok = arbiter.step(controller)
    assert(ok == true and controller.state.arbiter.urgent and controller.state.arbiter.urgent.request_id == grant_id,
        "test setup must grant an urgent item lease")

    local function request(value)
        local calls_before = #controller_calls
        local handled = action_executor.consumer(controller, {topic = "action.request", value = value})
        action_executor.flush(controller)
        return handled, bus.last("action.result").value, #controller_calls - calls_before
    end

    local handled, result, executed = request({
        plugin = "survival", request_id = "action:survival:1:9", lease = "plugin:survival:1:2",
        slot = "item", op = "use_item", item = 2000000,
    })
    assert(handled == true and executed == 0 and result.accepted == false and result.reason == "lease_invalid",
        "a mismatched lease must not execute and must report lease_invalid")

    executed = select(3, request({
        plugin = "survival", request_id = "action:survival:1:10", lease = grant_id,
        slot = "item", op = "use_item", item = 2000000,
    }))
    result = bus.last("action.result").value
    assert(executed == 1 and result.accepted == true, "a matching lease must execute the item action")

    controller.tick.time = controller.tick.time + 10
    executed = select(3, request({
        plugin = "survival", request_id = "action:survival:1:11", lease = grant_id,
        slot = "item", op = "use_item", item = 2000000,
    }))
    result = bus.last("action.result").value
    assert(executed == 0 and result.accepted == false and result.reason == "lease_invalid",
        "an expired lease must not execute even before the next arbitration pass clears it")

    local valid = arbiter.lease_valid(controller, "survival", grant_id, "item")
    assert(valid == false, "lease_valid must reject the expired lease")
end

-- 4) release_item 免租约（安全放槽），未知 op/slot 与非法 request_id 被拒。
do
    local bus = new_bus()
    local controller, controller_calls = new_controller(bus, ROOT .. "/invalid-controller")
    local function request(value)
        local calls_before = #controller_calls
        local handled = action_executor.consumer(controller, {topic = "action.request", value = value})
        action_executor.flush(controller)
        return handled, bus.last("action.result").value, #controller_calls - calls_before
    end

    local handled, result, executed = request({
        plugin = "survival", request_id = "action:survival:2:1",
        slot = "item", op = "release_item",
    })
    assert(handled == true and executed == 1 and controller_calls[1] == "release" and result.accepted == true,
        "release_item must execute without a lease field at all")

    local cases = {
        {name = "no granted lease", value = {plugin = "survival", request_id = "action:survival:2:7",
            lease = "plugin:survival:2:1", slot = "item", op = "use_item", item = 2000000},
            reason = "lease_invalid"},
        {name = "unknown op", value = {plugin = "survival", request_id = "action:survival:2:2", lease = "",
            slot = "item", op = "attack"}, reason = "unknown_op"},
        {name = "unknown slot", value = {plugin = "survival", request_id = "action:survival:2:3", lease = "",
            slot = "move", op = "release_item"}, reason = "unknown_op"},
        {name = "illegal request_id", value = {plugin = "survival", request_id = "bad id/$", lease = "",
            slot = "item", op = "release_item"}, reason = "invalid_request"},
        {name = "missing item", value = {plugin = "survival", request_id = "action:survival:2:4",
            lease = "plugin:survival:2:1", slot = "item", op = "use_item"}, reason = "invalid_request"},
        {name = "invalid item", value = {plugin = "survival", request_id = "action:survival:2:5",
            lease = "plugin:survival:2:1", slot = "item", op = "use_item", item = 0},
            reason = "invalid_request"},
        {name = "item on release", value = {plugin = "survival", request_id = "action:survival:2:6", lease = "",
            slot = "item", op = "release_item", item = 2000000}, reason = "invalid_request"},
    }
    for _, case in ipairs(cases) do
        local _, case_result, case_executed = request(case.value)
        assert(case_executed == 0 and case_result.accepted == false and case_result.reason == case.reason,
            case.name .. " must be rejected with reason " .. case.reason)
    end
    assert(#controller_calls == 1, "invalid requests must never reach player.use_item")
end

-- 5) lease_valid 只读查询：wildcard 槽集授权任意槽，非法参数返回 false。
do
    local bus = new_bus()
    local lease_root = ROOT .. "/lease-query"
    os.execute("mkdir -p " .. lease_root)
    local controller = {tick = {index = 3, time = 3}, state = {bot_root = lease_root},
        events = bus, game = {player = {}}}
    bus.publish("intent.normal", {
        plugin = "hunt", request_id = "plugin:hunt:3:1", level = "normal", intent = "hunt",
        score = 1, slots = "", ttl_ms = 5000,
    })
    local ok = arbiter.step(controller)
    assert(ok == true and controller.state.arbiter.holder
        and controller.state.arbiter.holder.request_id == "plugin:hunt:3:1")
    assert(arbiter.lease_valid(controller, "hunt", "plugin:hunt:3:1", "item") == true,
        "wildcard lease must authorize any slot")
    assert(arbiter.lease_valid(controller, "hunt", "plugin:hunt:3:1", "move") == true,
        "wildcard lease must authorize any slot")
    assert(arbiter.lease_valid(controller, "survival", "plugin:hunt:3:1", "item") == false,
        "lease is bound to the requesting plugin")
    assert(arbiter.lease_valid(controller, "hunt", "bad id", "item") == false,
        "invalid request ids cannot validate")
end

-- 6) action_proxy=0 回退：不产生 action.request，本地直接调用 player.use_item。
do
    local root = prepare_root("fallback", "action_proxy=0\n")
    local bus = new_bus()
    local survival_context, survival_calls = new_survival(bus, root)
    for _ = 1, 10 do
        survival_context.tick.time = survival_context.tick.time + 0.1
        survival_context.tick.index = survival_context.tick.index + 1
        survival.step(survival_context)
    end
    assert(#survival_calls == 0, "action_proxy=0 must still wait for the arbitration grant")
    local urgent = bus.last("intent.urgent").value
    bus.publish("decision.grant", {
        plugin = "survival", request_id = urgent.request_id, intent = "sustain",
        level = "urgent", reason = "urgent", slots = "item",
    })
    for _ = 1, 3 do
        survival_context.tick.time = survival_context.tick.time + 0.1
        survival_context.tick.index = survival_context.tick.index + 1
        survival.step(survival_context)
    end
    assert(count_calls(survival_calls, 2000000) >= 1,
        "action_proxy=0 must submit the potion through the survival session")
    assert(bus.count("action.request") == 0, "action_proxy=0 must not publish action requests")
end

-- 7) 请求发布失败：立即切回本地直提保证自保，并限频记录 action_proxy_degrade。
do
    local root = prepare_root("publish-failure")
    local controller_root = ROOT .. "/publish-failure-controller"
    os.execute("mkdir -p " .. controller_root)
    local bus = new_bus()
    local survival_context, survival_calls = new_survival(bus, root)
    local controller, _ = new_controller(bus, controller_root)
    round(survival_context, controller) -- 门禁拦截并置 want
    round(survival_context, controller) -- 发布紧急意图，主控授予 item 租约
    assert(controller.state.arbiter.urgent ~= nil, "test setup must grant the urgent item lease")
    bus.reject_topics["action.request"] = true
    round(survival_context, controller) -- 收到 grant 后发请求，请求被总线拒绝
    round(survival_context, controller)
    assert(count_calls(survival_calls, 2000000) >= 1,
        "request publish failure must fall back to local submission to keep the character alive")
    assert(survival_context.state.survival_arbiter.degraded == true,
        "request publish failure must mark the proxy degraded")
    assert(bus.count("action.request") == 0, "the rejected request must not reach the bus")
    local log = event_log(root)
    assert(count_text(log, '"survival/action_proxy_degrade"') == 1,
        "publish failure must be recorded once as survival/action_proxy_degrade")
    assert(log:find("publish_failed", 1, true) ~= nil, "degrade event must name the publish failure")
end

-- 8) 主控缺席：申请 5 秒无裁决后降级为本地直提，并记录代理降级（限频）。
do
    local root = prepare_root("absent")
    local bus = new_bus()
    local survival_context, survival_calls = new_survival(bus, root)
    for _ = 1, 45 do
        survival_context.tick.time = survival_context.tick.time + 0.1
        survival_context.tick.index = survival_context.tick.index + 1
        survival.step(survival_context)
    end
    assert(#survival_calls == 0, "survival must wait for the controller before degrading")
    for _ = 1, 15 do
        survival_context.tick.time = survival_context.tick.time + 0.1
        survival_context.tick.index = survival_context.tick.index + 1
        survival.step(survival_context)
    end
    assert(survival_context.state.survival_arbiter.degraded == true, "missing controller must degrade")
    assert(count_calls(survival_calls, 2000000) >= 1, "missing controller must degrade to local submission")
    local log = event_log(root)
    assert(count_text(log, '"survival/action_proxy_degrade"') == 1,
        "controller absence must record one action_proxy_degrade")
    assert(count_text(log, '"survival/arbiter_degrade"') == 1, "the existing arbitration degrade record is kept")
    assert(log:find("grant_unavailable", 1, true) ~= nil, "degrade event must name grant_unavailable")
end

-- 9) 动作结果拒绝只做限频审计，不改变门禁状态机。
do
    local root = prepare_root("rejected")
    local bus = new_bus()
    local survival_context, _ = new_survival(bus, root, 90)
    local function result_event(request_id)
        bus.publish("action.result", {
            plugin = "survival", request_id = request_id, slot = "item", op = "use_item",
            accepted = false, reason = "lease_invalid",
        })
    end
    local function tick()
        survival_context.tick.time = survival_context.tick.time + 0.1
        survival_context.tick.index = survival_context.tick.index + 1
        survival.step(survival_context)
    end
    result_event("action:survival:0:1")
    result_event("action:survival:0:2")
    tick()
    result_event("action:survival:0:3")
    tick()
    assert(count_text(event_log(root), '"survival/action_rejected"') == 1,
        "rejections inside the log interval must be rate limited")
    survival_context.tick.time = survival_context.tick.time + 11
    result_event("action:survival:0:4")
    tick()
    assert(count_text(event_log(root), '"survival/action_rejected"') == 2,
        "a later rejection outside the interval must be recorded again")
    assert(survival_context.state.survival_arbiter.degraded == false,
        "rejected results must not change the degrade state machine")
end

-- 10) 主控接线：main.lua 的 consumer 链先影子、后动作执行器，且注册 dispatch 闭包。
do
    local file = assert(io.open("bot/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    local shadow_at = source:find("shadow.consumer(context, event)", 1, true)
    local executor_at = source:find("action_executor.consumer(context, event)", 1, true)
    assert(shadow_at ~= nil and executor_at ~= nil and shadow_at < executor_at,
        "main consumer chain must call shadow.consumer before action_executor.consumer")
    assert(source:find("arbiter.set_consumer, context, dispatch_consumer", 1, true) ~= nil,
        "main must register the dispatch consumer chain with the arbiter")
    assert(source:find("action_executor.flush, context", 1, true) ~= nil,
        "main must flush the deferred action executor queue at tick end")
end

-- 11) action_client 参数校验：非法插件/租约/物品不发布请求。
do
    local bus = new_bus()
    local context = {tick = {index = 1}, state = {}, events = bus}
    assert(action_client.request(context, "bad plugin", "item", "release_item", {}) == nil)
    assert(action_client.request(context, "survival", "item", "attack", {}) == nil)
    assert(action_client.request(context, "survival", "item", "use_item", {}) == nil)
    assert(action_client.request(context, "survival", "item", "use_item",
        {lease = "plugin:survival:1:1", item = 0}) == nil)
    assert(action_client.request(context, "survival", "item", "release_item",
        {item = 2000000}) == nil)
    assert(action_client.request(context, string.rep("a", 128), "item", "release_item", {}) == nil,
        "a request id beyond the byte limit must be rejected locally")
    assert(bus.count("action.request") == 0, "invalid client inputs must not publish requests")
    local request_id = action_client.request(context, "survival", "item", "release_item", {lease = ""})
    assert(type(request_id) == "string" and request_id:find("^action:survival:1:%d+$") ~= nil,
        "valid release requests return the generated request_id")
    assert(bus.count("action.request") == 1, "valid client request must publish once")
end

-- 12) 持续需求时 urgent 租约续期：同 request_id 重发刷新 TTL，不重复 grant，
--     避免 5s 到期释放造成代理 lease_invalid 抖动；需求解除后正常 release。
do
    local root = prepare_root("renewal")
    local controller_root = ROOT .. "/renewal-controller"
    os.execute("mkdir -p " .. controller_root)
    local bus = new_bus()
    local survival_context, survival_calls = new_survival(bus, root, 40)
    local controller, controller_calls = new_controller(bus, controller_root)
    drive_to_use(survival_context, controller)
    local arbiter_state = survival_context.state.survival_arbiter
    assert(arbiter_state.granted == true and arbiter_state.grant_request ~= nil)
    local lease = arbiter_state.grant_request
    local grants_before = bus.count("decision.grant", function(value) return value.request_id == lease end)
    -- 持续低血 6 秒：若无续租，5s TTL 到期会释放窗口并产生 lease_invalid。
    for _ = 1, 6 do round(survival_context, controller, 1.0) end
    assert(arbiter_state.granted == true, "sustained need must keep the survival lease granted")
    assert(#survival_calls == 0, "renewal loop must still not submit items in the survival session")
    assert(controller.state.arbiter.urgent ~= nil
        and controller.state.arbiter.urgent.request_id == lease,
        "renewal must keep the controller urgent window alive beyond the 5s ttl")
    assert(bus.count("decision.grant", function(value) return value.request_id == lease end) == grants_before,
        "renewal must not publish another grant")
    assert(bus.count("decision.release", function(value) return value.request_id == lease end) == 0,
        "renewal must prevent the ttl release")
    assert(bus.count("intent.urgent", function(value) return value.request_id == lease end) >= 1,
        "survival must republish its held request_id for renewal")
    assert(controller.state.arbiter.stats.renewed >= 1, "controller must count the lease renewal")
    assert(count_text(event_log(root), "survival/action_rejected") == 0,
        "sustained need must not produce proxied action rejections")
    -- 需求解除：恢复 HP 后应正常 release 并放槽。
    survival_context.game.character.hp = 90
    for _ = 1, 4 do round(survival_context, controller) end
    assert(arbiter_state.granted == false, "cleared need must release the survival lease")
    assert(bus.count("decision.release", function(value) return value.request_id == lease end) >= 1,
        "cleared need must release the controller window")
    assert(count_calls(controller_calls, "release") >= 1, "cleared need must release the proxied item slot")
end


-- 9) 养成事务槽（equip/auto_ap/skill_up，T4.2c 切片 2）：持有对应槽租约时由
--    主控执行；字段类型、槽位声明与租约都在主控边界校验。
local function new_growth_controller(bus, root)
    local calls = {equip = 0, auto_ap = 0, skill_up = 0}
    local player = {
        equip = function(object_ref, destination)
            assert(math.type(destination) == "integer",
                "native equip requires an integer destination slot")
            calls.equip = calls.equip + 1
            calls.object_ref, calls.destination = object_ref, destination
            return true, "equip_dispatched"
        end,
        auto_ap = function(...)
            assert(select("#", ...) == 0, "auto_ap must use the no-argument runtime contract")
            calls.auto_ap = calls.auto_ap + 1
            return true, "auto_ap_requested"
        end,
        skill_up = function(skill_id)
            calls.skill_up = calls.skill_up + 1
            calls.skill_id = skill_id
            return true, "skill_up_requested"
        end,
    }
    local context = {
        tick = {time = 0, index = 0},
        state = {bot_root = root},
        events = bus,
        game = {player = player},
    }
    arbiter.set_consumer(context, function(ctx, event)
        if shadow.consumer(ctx, event) then return true end
        return action_executor.consumer(ctx, event)
    end)
    return context, calls
end

local function grant_lease(bus, controller, plugin, request_id, slots)
    bus.publish("intent.normal", {
        plugin = plugin, request_id = request_id, level = "normal", intent = "growth",
        score = 0.9, exclusive = true, slots = slots, ttl_ms = 10000,
    })
    controller.tick.time = controller.tick.time + 0.1
    controller.tick.index = controller.tick.index + 1
    local ok, result, reason = arbiter.step(controller)
    assert(ok == true, "controller arbiter step must not fail: " .. tostring(result) .. " " .. tostring(reason))
    assert(controller.state.arbiter.holder ~= nil
        and controller.state.arbiter.holder.request_id == request_id,
        "test setup must grant the " .. plugin .. " lease")
end

do
    local bus = new_bus()
    local root = ROOT .. "/growth-equip-controller"
    os.execute("mkdir -p " .. root)
    local controller, calls = new_growth_controller(bus, root)
    local lease = "growth:equipment:window-1:equipment-session"
    grant_lease(bus, controller, "growth:equipment", lease, "equip,move")
    local function request(value)
        local before = calls.equip
        local handled = action_executor.consumer(controller, {topic = "action.request", value = value})
        action_executor.flush(controller)
        return handled, bus.last("action.result").value, calls.equip - before
    end

    local _, result, executed = request({
        plugin = "growth:equipment", request_id = "action:growth:1:1", lease = lease,
        slot = "equip", op = "equip", object_ref = "eq1:instance:run:1", destination_slot = -11,
    })
    assert(result.accepted == true and executed == 1 and calls.destination == -11,
        "a matching equip lease must execute the native equip exactly once in the controller session")

    local cases = {
        {name = "missing lease", value = {plugin = "growth:equipment", request_id = "action:growth:1:2",
            lease = "", slot = "equip", op = "equip", object_ref = "eq1", destination_slot = -11},
            reason = "invalid_request"},
        {name = "mismatched lease", value = {plugin = "growth:equipment", request_id = "action:growth:1:3",
            lease = "growth:equipment:window-1:other", slot = "equip", op = "equip",
            object_ref = "eq1", destination_slot = -11}, reason = "lease_invalid"},
        {name = "empty object_ref", value = {plugin = "growth:equipment", request_id = "action:growth:1:4",
            lease = lease, slot = "equip", op = "equip", object_ref = "", destination_slot = -11},
            reason = "invalid_request"},
        {name = "zero destination slot", value = {plugin = "growth:equipment", request_id = "action:growth:1:5",
            lease = lease, slot = "equip", op = "equip", object_ref = "eq1", destination_slot = 0},
            reason = "invalid_request"},
        {name = "float destination slot", value = {plugin = "growth:equipment", request_id = "action:growth:1:6",
            lease = lease, slot = "equip", op = "equip", object_ref = "eq1", destination_slot = -11.5},
            reason = "invalid_request"},
        {name = "slot op mismatch", value = {plugin = "growth:equipment", request_id = "action:growth:1:7",
            lease = lease, slot = "move", op = "equip", object_ref = "eq1", destination_slot = -11},
            reason = "unknown_op"},
        {name = "unexpected item field", value = {plugin = "growth:equipment", request_id = "action:growth:1:8",
            lease = lease, slot = "equip", op = "equip", object_ref = "eq1", destination_slot = -11,
            item = 2000000}, reason = "invalid_request"},
    }
    for _, case in ipairs(cases) do
        local _, case_result, case_executed = request(case.value)
        assert(case_executed == 0 and case_result.accepted == false and case_result.reason == case.reason,
            case.name .. " must be rejected with reason " .. case.reason)
    end
    assert(calls.equip == 1, "rejected equip requests must never reach the native equip")

    controller.tick.time = controller.tick.time + 11
    local _, expired_result, expired_executed = request({
        plugin = "growth:equipment", request_id = "action:growth:1:9", lease = lease,
        slot = "equip", op = "equip", object_ref = "eq1", destination_slot = -11,
    })
    assert(expired_executed == 0 and expired_result.reason == "lease_invalid",
        "an expired equip lease must not execute")

    local log = event_log(root)
    assert(count_text(log, '"action/execute"') >= 1
        and count_text(log, '"accepted":true,"destination_slot":-11') == 1,
        "the executed equip must be audited exactly once as accepted with its destination slot")
end

do
    local bus = new_bus()
    local root = ROOT .. "/growth-ap-controller"
    os.execute("mkdir -p " .. root)
    local controller, calls = new_growth_controller(bus, root)
    local lease = "growth:ap:window-2:ap-session"
    grant_lease(bus, controller, "growth:ap", lease, "auto_ap")
    local function request(value)
        local before = calls.auto_ap
        local handled = action_executor.consumer(controller, {topic = "action.request", value = value})
        action_executor.flush(controller)
        return handled, bus.last("action.result").value, calls.auto_ap - before
    end
    local _, result, executed = request({
        plugin = "growth:ap", request_id = "action:growth:2:1", lease = lease,
        slot = "auto_ap", op = "auto_ap",
    })
    assert(result.accepted == true and executed == 1,
        "a matching auto_ap lease must execute the no-argument native call once")
    local cases = {
        {name = "item field", value = {plugin = "growth:ap", request_id = "action:growth:2:2",
            lease = lease, slot = "auto_ap", op = "auto_ap", item = 2000000}, reason = "invalid_request"},
        {name = "slot op mismatch", value = {plugin = "growth:ap", request_id = "action:growth:2:3",
            lease = lease, slot = "item", op = "auto_ap"}, reason = "unknown_op"},
    }
    for _, case in ipairs(cases) do
        local _, case_result, case_executed = request(case.value)
        assert(case_executed == 0 and case_result.accepted == false and case_result.reason == case.reason,
            case.name .. " must be rejected with reason " .. case.reason)
    end
end

do
    local bus = new_bus()
    local root = ROOT .. "/growth-sp-controller"
    os.execute("mkdir -p " .. root)
    local controller, calls = new_growth_controller(bus, root)
    local lease = "growth:sp:window-3:sp-session"
    grant_lease(bus, controller, "growth:sp", lease, "skill_up")
    local function request(value)
        local before = calls.skill_up
        local handled = action_executor.consumer(controller, {topic = "action.request", value = value})
        action_executor.flush(controller)
        return handled, bus.last("action.result").value, calls.skill_up - before
    end
    local _, result, executed = request({
        plugin = "growth:sp", request_id = "action:growth:3:1", lease = lease,
        slot = "skill_up", op = "skill_up", skill_id = 2001005,
    })
    assert(result.accepted == true and executed == 1 and calls.skill_id == 2001005,
        "a matching skill_up lease must execute the native skill up once")
    local cases = {
        {name = "zero skill id", value = {plugin = "growth:sp", request_id = "action:growth:3:2",
            lease = lease, slot = "skill_up", op = "skill_up", skill_id = 0}, reason = "invalid_request"},
        {name = "missing skill id", value = {plugin = "growth:sp", request_id = "action:growth:3:3",
            lease = lease, slot = "skill_up", op = "skill_up"}, reason = "invalid_request"},
        {name = "unexpected skill id on equip slot", value = {plugin = "growth:sp",
            request_id = "action:growth:3:4", lease = lease, slot = "item", op = "skill_up",
            skill_id = 2001005}, reason = "unknown_op"},
    }
    for _, case in ipairs(cases) do
        local _, case_result, case_executed = request(case.value)
        assert(case_executed == 0 and case_result.accepted == false and case_result.reason == case.reason,
            case.name .. " must be rejected with reason " .. case.reason)
    end
end

-- 10) 养成 worker 经代理提交：AP 会话不直接调用 auto_ap，主控收到请求后执行一次。
do
    local guard = require("lib.ap_guard")
    local root = prepare_root("growth-ap-worker")
    local controller_root = ROOT .. "/growth-ap-worker-controller"
    os.execute("mkdir -p " .. controller_root)
    local bus = new_bus()
    local controller, controller_calls = new_growth_controller(bus, controller_root)
    local worker_calls = 0
    local ctx = {
        tick = {time = 0, index = 0, script_id = "ap-worker-session"},
        state = {bot_root = root, bot = {config = {}}},
        events = bus,
        game = {player = {
            stop = function() return true end,
            auto_ap = function() worker_calls = worker_calls + 1; return true, "auto_ap_requested" end,
        }},
    }
    ctx.state.growth_arbiter = {enabled = true, granted = true, request_id = "growth:ap:window:ap-worker-session"}
    grant_lease(bus, controller, "growth:ap", ctx.state.growth_arbiter.request_id, "auto_ap")
    local world = {ready = true, now = 0, scene_generation = 1,
        character = {id = 1, job = 100, ap = 5, strength = 10, dexterity = 4, intelligence = 4, luck = 4}}
    local result = guard.step(ctx, world)
    assert(result.action_owned == true and worker_calls == 0,
        "a proxied AP worker must not call auto_ap in its own session")
    assert(bus.count("action.request") == 1, "the AP worker must publish exactly one action request")
    local request = bus.last("action.request").value
    assert(request.plugin == "growth:ap" and request.slot == "auto_ap" and request.op == "auto_ap"
        and request.lease == ctx.state.growth_arbiter.request_id,
        "the AP request must carry the growth plugin id, auto_ap slot and current lease")
    assert(request.request_id:match("^action:growth:ap:%d+:%d+$") ~= nil,
        "the growth action request id must use the action:<plugin>:<tick>:<seq> format")
    controller.tick.time, controller.tick.index = 0.1, 1
    local ok = arbiter.step(controller)
    action_executor.flush(controller)
    assert(ok == true and controller_calls.auto_ap == 1,
        "the controller must execute the proxied auto_ap exactly once")
    assert(bus.last("action.result").value.accepted == true, "the controller must accept the AP transaction")
    local pending = guard.step(ctx, world)
    assert(pending.block_dynamic == true and pending.reason == "ap_confirmation_pending" and worker_calls == 0,
        "the AP worker must wait for live observation instead of retrying")
end

-- 11) 发布失败时回退本地直提并限频记录；租约缺失时不绕过仲裁提交，并撤掉 receipt。
do
    local guard = require("lib.ap_guard")
    local root = prepare_root("growth-ap-degrade")
    local bus = new_bus()
    bus.reject_topics["action.request"] = true
    local worker_calls = 0
    local ctx = {
        tick = {time = 0, index = 0, script_id = "ap-degrade-session"},
        state = {bot_root = root, bot = {config = {}}},
        events = bus,
        game = {player = {
            stop = function() return true end,
            auto_ap = function() worker_calls = worker_calls + 1; return true, "auto_ap_requested" end,
        }},
    }
    ctx.state.growth_arbiter = {enabled = true, granted = true, request_id = "growth:ap:window:degrade"}
    local world = {ready = true, now = 0, scene_generation = 1,
        character = {id = 1, job = 100, ap = 5, strength = 10, dexterity = 4, intelligence = 4, luck = 4}}
    local result = guard.step(ctx, world)
    assert(worker_calls == 1 and result.action_owned == true,
        "a rejected action.request must fall back to local submission")
    assert(bus.count("action.request") == 0, "the rejected request must not reach the bus")
    local log = event_log(root)
    assert(count_text(log, "growth/action_proxy_degrade") == 1,
        "the publish failure must be recorded once as growth/action_proxy_degrade")
    assert(log:find("publish_rejected", 1, true) ~= nil, "the degrade event must name the publish failure")
end

do
    local guard = require("lib.ap_guard")
    local root = prepare_root("growth-ap-lease-missing")
    local bus = new_bus()
    local worker_calls = 0
    local ctx = {
        tick = {time = 0, index = 0, script_id = "ap-lease-missing"},
        state = {bot_root = root, bot = {config = {}}, growth_receipt_path = ""},
        events = bus,
        game = {player = {
            stop = function() return true end,
            auto_ap = function() worker_calls = worker_calls + 1; return true, "auto_ap_requested" end,
        }},
    }
    ctx.state.growth_receipt_path = root .. "/growth-ap.receipt.lua"
    ctx.state.growth_arbiter = {enabled = true, granted = false, request_id = "growth:ap:window:missing"}
    local world = {ready = true, now = 0, scene_generation = 1,
        character = {id = 1, job = 100, ap = 5, strength = 10, dexterity = 4, intelligence = 4, luck = 4}}
    local result = guard.step(ctx, world)
    assert(worker_calls == 0 and result.block_dynamic == true and result.status == "waiting",
        "a missing lease must keep the AP worker waiting without local submission")
    assert(io.open(ctx.state.growth_receipt_path, "r") == nil,
        "the lease_unavailable path must clear the staged receipt")
end

-- 12) action_client 本地校验与 enabled 开关：非法字段在发布前拒绝，action_proxy=0 关闭代理。
do
    local root = prepare_root("client-validation")
    local bus = new_bus()
    local ctx = {tick = {time = 0, index = 0}, state = {bot_root = root}, events = bus}
    local cases = {
        {name = "equip missing object ref", fields = {lease = "l", destination_slot = -11}, reason = "invalid_object_ref"},
        {name = "equip bad destination", fields = {lease = "l", object_ref = "ref", destination_slot = 0},
            reason = "invalid_destination_slot"},
        {name = "skill_up bad skill", fields = {lease = "l", skill_id = 0}, reason = "invalid_skill_id"},
        {name = "auto_ap with item", fields = {lease = "l", item = 2000000}, reason = "invalid_item"},
        {name = "use_item missing item", fields = {lease = "l"}, reason = "invalid_item"},
        {name = "missing lease", fields = {object_ref = "ref", destination_slot = -11}, reason = "invalid_lease"},
    }
    local slots = {"equip", "equip", "skill_up", "auto_ap", "item", "equip"}
    local ops = {"equip", "equip", "skill_up", "auto_ap", "use_item", "equip"}
    for index, case in ipairs(cases) do
        local request_id, reason = action_client.request(ctx, "growth:test", slots[index], ops[index], case.fields)
        assert(request_id == nil and reason == case.reason,
            case.name .. " must be rejected locally with " .. case.reason .. ", got " .. tostring(reason))
    end
    local slot_mismatch = select(2, action_client.request(ctx, "growth:test", "item", "auto_ap", {lease = "l"}))
    assert(slot_mismatch == "unknown_op", "an op must be bound to its declared action slot")
    assert(bus.count("action.request") == 0, "locally rejected requests must not reach the bus")

    assert(action_client.enabled(ctx, root) == true, "events plus default config must enable the proxy")
    local disabled_root = prepare_root("client-disabled", "action_proxy=0\n")
    local disabled = {tick = {time = 0, index = 0}, state = {bot_root = disabled_root}, events = bus}
    assert(action_client.enabled(disabled, disabled_root) == false, "action_proxy=0 must disable the proxy")
    local no_events = {tick = {time = 0, index = 0}, state = {bot_root = root}}
    assert(action_client.enabled(no_events, root) == false, "a missing event bus must disable the proxy")
end

os.execute("rm -rf " .. ROOT)
print("action proxy tests passed")
