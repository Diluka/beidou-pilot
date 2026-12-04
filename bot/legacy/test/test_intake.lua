package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T7 统一外部意图入口契约测试：用真实 lib.arbiter 模拟主控外部通道，假总线
-- publish 处拒绝非标量 value（与 Runtime 一致），验证 CLI/Web/聊天三源命令写入
-- 同一 latest-only 序列、紧急事件持有期间不打断、强制切换、TTL 过期、来源识别、
-- 回退开关与 main 接线。

local arbiter = require("legacy.lib.arbiter")
local action_executor = require("legacy.lib.action_executor")
local io_module = require("lib.io")

-- 审计桩：拦截 intake/* 与 arbiter/* 事件；真实 lib.io 保留给邮箱来源用例。
local saved_io = package.loaded["lib.io"]
local audits = {}
package.loaded["lib.io"] = {
    event = function(_, kind, data)
        audits[#audits + 1] = {kind = kind, data = data}
        return true
    end,
}
local intake = require("legacy.lib.intake")

local ROOT = "tmp/bot-intake-test"
os.execute("rm -rf " .. ROOT)
os.execute("mkdir -p " .. ROOT)

local function new_bus()
    local bus = {events = {}, cursor = 0, next_seq = 0}
    function bus.publish(topic, value, options)
        -- 与真实 Runtime 一致：事件值只支持浅层标量，嵌套表会让发布失败。
        for key, field in pairs(value) do
            assert(type(field) == "boolean" or type(field) == "number" or type(field) == "string",
                "intake payload field must be scalar: " .. tostring(key))
        end
        bus.next_seq = bus.next_seq + 1
        bus.events[#bus.events + 1] = {
            seq = bus.next_seq,
            topic = topic,
            level = options and options.level or "normal",
            ttl_ms = options and options.ttl_ms,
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
    function bus.all(topic)
        local list = {}
        for _, event in ipairs(bus.events) do
            if topic == nil or event.topic == topic then list[#list + 1] = event end
        end
        return list
    end
    function bus.count(topic, predicate)
        local total = 0
        for _, event in ipairs(bus.events) do
            if event.topic == topic and (predicate == nil or predicate(event.value)) then total = total + 1 end
        end
        return total
    end
    function bus.last(topic, predicate)
        for index = #bus.events, 1, -1 do
            local event = bus.events[index]
            if event.topic == topic and (predicate == nil or predicate(event.value)) then return event end
        end
    end
    function bus.push(topic, value)
        -- 模拟其他会话发布事件（例如 survival 紧急意图）。
        return bus.publish(topic, value, {level = "urgent", ttl_ms = 2000})
    end
    return bus
end

local function new_context(name)
    local root = ROOT .. "/" .. name
    os.execute("mkdir -p " .. root)
    local context = {
        tick = {index = 0, time = 0, script_id = "main"},
        state = {bot_root = root},
        events = new_bus(),
    }
    arbiter.set_consumer(context, function(ctx, event)
        if action_executor.consumer(ctx, event) then return true end
        return intake.consumer(ctx, event)
    end)
    return context
end

local function step(context, seconds)
    context.tick.index = context.tick.index + 1
    context.tick.time = context.tick.time + (seconds or 0.1)
    local ok, result, reason = arbiter.step(context)
    assert(ok == true, "arbiter step must not fail: " .. tostring(result) .. " " .. tostring(reason))
end

local function command(id, kind, extra)
    local value = {id = id, kind = kind, _ok = true, source = "host", ttl = 0}
    for key, item in pairs(extra or {}) do value[key] = item end
    return value
end

local function audit_count(kind)
    local total = 0
    for _, entry in ipairs(audits) do
        if entry.kind == kind then total = total + 1 end
    end
    return total
end

local function last_audit(kind)
    for index = #audits, 1, -1 do
        if audits[index].kind == kind then return audits[index] end
    end
end

local function external_grants(bus)
    return bus.count("decision.grant", function(value) return value.level == "external" end)
end

-- 0) 假总线与 Runtime 一致：嵌套 value 直接拒绝；intent.external 用 urgent 级别、
--    2000ms 事件 TTL 发布。
do
    local bus = new_bus()
    assert(pcall(bus.publish, "intent.external", {nested = {}}) == false,
        "fake bus must reject non-scalar event values like Runtime")
    local context = new_context("payload")
    assert(intake.submit(context, command("c1", "hunt")) == true)
    local event = context.events.last("intent.external")
    assert(event and event.level == "urgent" and event.ttl_ms == 2000,
        "intent.external must publish at urgent level with the bus event TTL")
end

-- 1) 基本链路：submit -> intent.external -> 仲裁 grant -> consumer 标记 -> step 返回
--    命令 -> complete 发 intent.release 并清状态。grant payload 带外部通道字段。
do
    local context = new_context("chain")
    local bus = context.events
    local cmd = command("c1", "hunt")
    assert(intake.submit(context, cmd) == true)
    assert(cmd._intake_request_id == "external:1")
    assert(context.state.intake.pending ~= nil and context.state.intake.current == nil)
    local intent_event = bus.last("intent.external").value
    assert(intent_event.plugin == "external" and intent_event.request_id == "external:1"
        and intent_event.intent == "hunt" and intent_event.score == 1 and intent_event.ttl_ms == 0,
        "intent.external payload must carry plugin/request_id/intent/score/ttl_ms")

    step(context) -- 主控 poll 到 intent.external 并授予，grants 先落后一 tick 可见
    assert(context.state.intake.current == nil, "grant decision is consumed on the next poll")
    assert(external_grants(bus) == 1)
    local grant = bus.last("decision.grant").value
    assert(grant.plugin == "external" and grant.request_id == "external:1" and grant.level == "external"
        and grant.intent == "hunt" and grant.slots == "", "external grant carries the T7 payload fields")

    step(context) -- consumer 消费 grant，标记 current
    assert(context.state.intake.current ~= nil and context.state.intake.pending == nil)
    assert(intake.step(context) == cmd)
    assert(intake.complete(context, cmd) == true)
    assert(context.state.intake.current == nil and cmd._intake_request_id == nil)
    local release = bus.last("intent.release")
    assert(release and release.value.request_id == "external:1" and release.ttl_ms == 2000)
    step(context)
    assert(context.state.arbiter.holder == nil, "complete must release the external holder window")
    assert(audit_count("intake/submit") >= 1 and audit_count("intake/grant") >= 1
        and audit_count("intake/apply") >= 1, "submit/grant/apply audits are written")
end

-- 2) latest-only：同一次邮箱批量连发两条，第一条写 superseded 回执并保留 _path，
--    事件只 grant 最新 request_id，只有第二条被应用。
do
    local context = new_context("latest")
    local bus = context.events
    local first = command("c1", "hunt")
    first._path = ROOT .. "/latest/queue/slot1.processing"
    local second = command("c2", "follow", {target = "Owner"})
    assert(intake.submit(context, first) == true)
    assert(intake.submit(context, second) == true)
    local receipts = context.state.receipt_outbox
    assert(#receipts == 1 and receipts[1] == first, "superseded command is queued for a rejected receipt")
    assert(first._ok == false and first._reason == "superseded" and first._path == ROOT .. "/latest/queue/slot1.processing",
        "superseded receipt keeps _path and reason")
    assert(context.state.intake.pending.request_id == "external:2", "only the latest intent stays pending")
    assert(bus.count("intent.external") == 2, "both submissions published one intent event each")

    step(context)
    assert(external_grants(bus) == 1, "a poll batch of external intents must grant only the latest")
    local grant = bus.last("decision.grant", function(value) return value.level == "external" end).value
    assert(grant.request_id == "external:2", "only the latest request id may be granted")
    step(context)
    assert(intake.step(context) == second)
    assert(bus.count("decision.grant", function(value) return value.request_id == "external:1" end) == 0,
        "the superseded request must never be granted")
    assert(intake.complete(context, second) == true)
    assert(audit_count("intake/superseded") >= 1)
end

-- 3) 紧急事件不打断：urgent 持有期间只保留最新 external，step 不返回命令；urgent
--    释放后授予并执行。
do
    local context = new_context("urgent")
    local bus = context.events
    bus.push("intent.urgent", {plugin = "survival", request_id = "plugin:survival:1:1", level = "urgent",
        intent = "sustain", score = 100, slots = "item", ttl_ms = 5000})
    step(context)
    assert(context.state.arbiter.urgent ~= nil, "test setup must grant the urgent window")

    local cmd = command("c1", "hunt")
    assert(intake.submit(context, cmd) == true)
    step(context)
    assert(context.state.arbiter.external_pending ~= nil, "external intent waits while urgent holds")
    assert(context.state.intake.current == nil)
    assert(intake.step(context) == nil, "urgent window must not interrupt into an external command")
    assert(external_grants(bus) == 0, "no external grant during the urgent window")

    bus.push("intent.release", {request_id = "plugin:survival:1:1"})
    step(context)
    assert(context.state.arbiter.urgent == nil)
    assert(external_grants(bus) == 1, "external intent executes after the urgent window releases")
    step(context)
    assert(intake.step(context) == cmd, "granted command returns once urgent is over")
    assert(intake.complete(context, cmd) == true)
end

-- 4) 强制切换：旧命令已应用（回执 done）但 holder 释放事件尚未被 poll 时提交新命令
--    -> 新命令授予并应用，旧回执保持 done。
do
    local context = new_context("switch")
    local bus = context.events
    local first = command("c1", "hunt")
    assert(intake.submit(context, first) == true)
    step(context)
    step(context)
    assert(intake.step(context) == first)
    first._ok = true
    assert(intake.complete(context, first) == true)
    local receipts = context.state.receipt_outbox
    assert(#receipts == 1 and receipts[1] == first and first._ok == true,
        "complete must write the done receipt through the Intake boundary")

    local second = command("c2", "stay")
    assert(intake.submit(context, second) == true)
    step(context) -- release(旧) 与 intent.external(新) 同批：释放旧 holder 后授予新窗口
    assert(external_grants(bus) == 2)
    local grant = bus.last("decision.grant", function(value) return value.level == "external" end).value
    assert(grant.request_id == "external:2")
    step(context)
    assert(intake.step(context) == second)
    second._ok = true
    assert(intake.complete(context, second) == true)
    receipts = context.state.receipt_outbox
    assert(#receipts == 2 and receipts[1] == first and receipts[2] == second,
        "old done receipt is not overwritten and the new receipt is appended")
end

-- 5) 未 complete 的已授予旧命令被新意图覆盖：容量 1 写 superseded 回执，外部通道
--    preempt 旧 holder 后授予并应用新命令。
do
    local context = new_context("preempt")
    local bus = context.events
    local first = command("c1", "hunt")
    assert(intake.submit(context, first) == true)
    step(context)
    step(context)
    assert(intake.step(context) == first) -- 已授予但未应用（模拟主控早退）
    local second = command("c2", "follow", {target = "Owner"})
    assert(intake.submit(context, second) == true)
    assert(first._ok == false and first._reason == "superseded", "uncompleted granted command is superseded")

    step(context)
    local preempt = bus.last("decision.preempt", function(value) return value.reason == "external" end)
    assert(preempt and preempt.value.plugin == "external" and preempt.value.request_id == "external:1"
        and preempt.value.level == "external", "external switch preempts the old holder")
    assert(external_grants(bus) == 2)
    step(context)
    assert(intake.step(context) == second, "newest intent is the only one applied")
    assert(intake.complete(context, second) == true)
end

-- 6) 来源识别：chat_/revive_ 前缀（原生聊天桥写 source=host）为 chat；source=cli
--    为 cli；source=host 为宿主适配器；source=web/chat 预留给独立适配器。
do
    local cases = {
        {name = "chat", cmd = command("chat_1", "hunt", {source = "host"}), origin = "chat"},
        {name = "revive", cmd = command("revive_1", "hunt", {source = "host"}), origin = "chat"},
        {name = "cli", cmd = command("cli_1", "hunt", {source = "cli"}), origin = "cli"},
        {name = "host", cmd = command("host_1", "hunt", {source = "host"}), origin = "host"},
        {name = "web", cmd = command("web_1", "hunt", {source = "web"}), origin = "web"},
    }
    for _, case in ipairs(cases) do
        local context = new_context("origin-" .. case.name)
        assert(intake.submit(context, case.cmd) == true)
        assert(context.state.intake.pending.origin == case.origin,
            case.name .. " origin must be identified")
        local entry = last_audit("intake/submit")
        assert(entry and entry.data.origin == case.origin, case.name .. " origin must reach the audit")
    end
end

-- 7) 命令分类：status/revive 与 _ok=false 保持立即路径；其余可执行业务命令进序列。
do
    local context = new_context("eligible")
    assert(intake.eligible(context, command("s1", "status")) == false, "status stays immediate")
    assert(intake.eligible(context, command("r1", "revive")) == false, "revive stays immediate")
    assert(intake.eligible(context, command("b1", "hunt", {_ok = false})) == false, "invalid commands stay immediate")
    assert(intake.eligible(context, command("b2", "unknown_kind")) == false)
    for _, kind in ipairs({"hunt", "follow", "travel", "move", "supply", "stop", "stay"}) do
        assert(intake.eligible(context, command("x-" .. kind, kind)) == true, kind .. " must enter Intake")
    end
    assert(intake.submit(context, command("s2", "status")) == false, "submit must reject immediate kinds")
end

-- 8) TTL 过期：ttl>0 的排队命令超时后撤销 -> intent.release、rejected=expired、不再返回。
do
    local context = new_context("ttl")
    local bus = context.events
    local expired = command("c1", "hunt", {ttl = 1, created_ms = os.time() * 1000 - 2000})
    assert(intake.submit(context, expired) == true)
    assert(intake.step(context) == nil)
    assert(context.state.intake.pending == nil, "expired pending intent is dropped")
    local release = bus.last("intent.release")
    assert(release and release.value.request_id == "external:1", "expiry releases the pending external request")
    local receipts = context.state.receipt_outbox
    assert(#receipts == 1 and receipts[1]._ok == false and receipts[1]._reason == "expired",
        "expired command gets a rejected=expired receipt")
    assert(intake.step(context) == nil, "expired command must never be returned")
    assert(audit_count("intake/preempt") >= 1)
end

-- 9) 回退：external_intake=0 或 Runtime 无 context.events 时 enabled/eligible 均为
--    false，主控保持旧立即路径。
do
    local root = ROOT .. "/fallback"
    os.execute("mkdir -p " .. root)
    local file = assert(io.open(root .. "/config.conf", "w"))
    file:write("external_intake=0\n")
    file:close()
    local disabled = {tick = {index = 1, time = 1}, state = {bot_root = root}, events = new_bus()}
    assert(intake.enabled(disabled) == false)
    assert(intake.eligible(disabled, command("c1", "hunt")) == false)

    local no_events = {tick = {index = 1, time = 1}, state = {bot_root = root}}
    assert(intake.enabled(no_events) == false)
    assert(intake.eligible(no_events, command("c1", "hunt")) == false)
end

-- 10) 邮箱来源白名单：host/cli/web/chat 合法，未知来源仍按 invalid_source 拒绝。
do
    local root = ROOT .. "/io-sources"
    os.execute("mkdir -p " .. root .. "/queue/done " .. root .. "/queue/rejected")
    local function write_command(slot, content)
        local file = assert(io.open(root .. "/queue/slot" .. slot .. ".cmd", "w"))
        file:write(content)
        file:close()
    end
    local context = {tick = {script_id = "test"}, state = {bot_root = root}}
    write_command(1, "id=io-web\nkind=hunt\nttl=0\nsource=web\n")
    write_command(2, "id=io-chat\nkind=hunt\nttl=0\nsource=chat\n")
    local polled = assert(io_module.poll(context, 1))
    assert(#polled == 2, "web/chat sources must parse")
    local sources = {}
    for _, item in ipairs(polled) do sources[item.source] = item._ok end
    assert(sources.web == true and sources.chat == true)
    write_command(3, "id=io-bad\nkind=hunt\nttl=0\nsource=unknown\n")
    polled = assert(io_module.poll(context, 2))
    assert(#polled == 1 and polled[1]._ok == false and polled[1]._reason == "invalid_source",
        "unknown source is still rejected by io")
end

-- 11) R2：命令准入与结算边界。身份/字符校验、立即回执、延迟回执与外部意图
--     complete 都由 Intake 统一收口。
do
    local context = new_context("settle")
    local hunt = command("c1", "hunt")
    assert(intake.admit(context, hunt, {id = 2}) == true, "matching identity is admitted")
    hunt.session_id = "other-session"
    assert(intake.admit(context, hunt, {id = 2}) == false and hunt._reason == "session_mismatch")
    hunt.session_id, hunt._ok = context.tick.script_id, true
    hunt.character_id = 3
    assert(intake.admit(context, hunt, {id = 2}) == false and hunt._reason == "character_changed")
    hunt.character_id = nil
    hunt._ok = true
    assert(intake.settle(context, hunt) == "settled")
    local receipts = context.state.receipt_outbox
    assert(#receipts == 1 and receipts[1] == hunt, "immediate command receipt is written by Intake settle")

    local stop = command("s1", "stop")
    stop._ok, stop.source, stop.session_id = true, "cli", context.tick.script_id
    assert(intake.settle(context, stop) == "defer" and stop._defer_receipt == true,
        "idle stop receipt is deferred until native release confirmation")
    assert(intake.finish_delayed(context, stop, true) == true and stop._receipt_reported)
    assert(#context.state.receipt_outbox == 2 and context.state.receipt_outbox[2]._ok == true)
    assert(intake.finish_delayed(context, stop, true) == false, "delayed receipt is written once")
    assert(#context.state.receipt_outbox == 2)

    -- CLI stop 经 Intake 授予：defer 只推迟回执，外部意图窗口必须同 tick 收口。
    local bus = context.events
    local granted = command("quick-stop", "stop", {source = "cli", session_id = "main", character_id = 7})
    assert(intake.submit(context, granted) == true)
    step(context)
    step(context)
    assert(context.state.intake.current ~= nil and context.state.intake.current.command == granted)
    local releases = bus.count("intent.release")
    local before = #context.state.receipt_outbox
    assert(intake.settle(context, granted) == "defer" and granted._defer_receipt == true)
    assert(context.state.intake.current == nil and granted._intake_request_id == nil,
        "deferred stop must release the external window in the same tick")
    assert(bus.count("intent.release") == releases + 1, "external window releases exactly once")
    assert(#context.state.receipt_outbox == before, "deferred stop must not write a receipt before release confirmation")
    assert(intake.finish_delayed(context, granted, true) == true)
    assert(#context.state.receipt_outbox == before + 1 and context.state.receipt_outbox[#context.state.receipt_outbox]._ok == true)

    -- complete 失败且非 defer 时回退 ack。
    local orphan = command("orphan", "hunt")
    orphan._intake_request_id = "external:missing"
    assert(intake.settle(context, orphan) == "settled")
    assert(#context.state.receipt_outbox == before + 2, "complete failure falls back to a receipt")

    -- _skip_receipt 只抑制回执，不抑制窗口收口。
    local skipped = command("skip", "hunt")
    skipped._skip_receipt = true
    assert(intake.settle(context, skipped) == "settled")
    assert(#context.state.receipt_outbox == before + 2)
end

-- 12) main 接线：consumer 链顺序 action_executor -> intake（影子通道已退役），
--     submit/step/admit/settle 调用与回退分支、早退保护都存在。
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    local executor_at = source:find("action_executor.consumer(context, event)", 1, true)
    local intake_at = source:find("return intake.consumer(context, event)", 1, true)
    assert(executor_at and intake_at and executor_at < intake_at,
        "main consumer chain must be action_executor -> intake")
    assert(source:find("intake.submit(context, command)", 1, true) ~= nil, "main must submit eligible commands")
    assert(source:find("intake.step(context)", 1, true) ~= nil, "main must reinsert granted commands")
    assert(source:find("intake.admit(context, command, character)", 1, true) ~= nil,
        "main must route identity admission through Intake")
    assert(source:find("intake.settle(context, command)", 1, true) ~= nil,
        "main must settle receipts and external windows through Intake")
    local publish_at = source:find("command_facts.publish_event(context, command, now)", 1, true)
    local settle_at = source:find("intake.settle(context, command)", 1, true)
    assert(publish_at and settle_at and publish_at < settle_at,
        "command event publication must stay before Intake settlement (R2 切片 6)")
    assert(source:find("intake.complete(context, command)", 1, true) == nil,
        "main must not call complete directly anymore")
    assert(source:find("if intake.enabled(context) then", 1, true) ~= nil, "main must gate on intake.enabled fallback")
    assert(source:find("not command._intake_request_id", 1, true) ~= nil,
        "early-return receipt path must skip granted intake commands")
    assert(source:find('require("lib.receipts")', 1, true) == nil,
        "main must not write receipts directly anymore")
    assert(source:find("intake.settle(context, command) == \"defer\"", 1, true) ~= nil,
        "main must honor the defer signal from settle")
    assert(source:find("memory.primary_idle_request = command", 1, true) ~= nil,
        "deferred stop must be recorded as primary_idle_request")
    assert(source:find("intake.finish_delayed(context, request, ok, reason)", 1, true) ~= nil,
        "main must route delayed idle receipts through Intake")
    assert(source:find("intake.ack(context, command)", 1, true) == nil,
        "main must not write receipts directly")
    local intake_file = assert(io.open("bot/legacy/lib/intake.lua", "r"))
    local intake_source = intake_file:read("*a")
    intake_file:close()
    assert(intake_source:find("M.ack(context, command)", 1, true) ~= nil,
        "Intake complete must write the receipt boundary")
    assert(intake_source:find("function M.settle(context, command)", 1, true) ~= nil,
        "Intake owns command settlement")
end

package.loaded["lib.io"] = saved_io
os.execute("rm -rf " .. ROOT)
print("intake tests passed")
