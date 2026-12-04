package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.3 R2 切片 6 命令事实契约测试：命令事件逐 kind 恰好一条且值只含浅层标量、
-- 持久命令状态投影字段与签名去重、行为命令映射逐 kind；并断言 main 只保留
-- lib.command_facts 调用、事件发布先于 Intake 结算。
local io_module = require("lib.io")
local old_event = io_module.event
local audits = {}
io_module.event = function(_, kind, data)
    audits[#audits + 1] = {kind = kind, data = data}
    return true
end

local command_facts = require("legacy.lib.command_facts")

local function new_bus()
    local bus = {events = {}, next_seq = 0}
    function bus.publish(topic, value, options)
        for key, field in pairs(value) do
            assert(type(field) == "boolean" or type(field) == "number" or type(field) == "string",
                "command event payload field must be scalar: " .. tostring(key))
        end
        bus.next_seq = bus.next_seq + 1
        bus.events[#bus.events + 1] = {seq = bus.next_seq, topic = topic, value = value, options = options}
        return bus.next_seq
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

local function new_shared()
    local shared = {published = {}}
    function shared.read() return nil end
    function shared.publish(topic, value, ttl, scope)
        shared.published[#shared.published + 1] = {topic = topic, value = value, ttl = ttl, scope = scope}
        return true
    end
    return shared
end

-- 1) 应用成功的业务命令逐 kind 恰好发布一条 command.<kind> 事件并写一次审计。
local bus = new_bus()
local context = {events = bus}
for _, kind in ipairs({"hunt", "follow", "stay", "stop", "move", "supply"}) do
    local command = {id = "cmd-" .. kind, kind = kind, source = "host", ttl = 0}
    if kind == "follow" then command.target = "Alice" end
    assert(command_facts.publish_event(context, command, 12) == nil)
    assert(bus.count("command." .. kind) == 1, kind .. " must publish exactly one command event")
    local event = bus.last("command." .. kind)
    assert(event.options and event.options.level == "normal", "command event must keep normal level")
    assert(event.value.kind == kind and event.value.request_id == "cmd-" .. kind
        and event.value.source == "host" and event.value.issued_at == 12 and event.value.ttl == 0,
        kind .. " command event fields changed")
    if kind == "follow" then
        assert(event.value.target == "Alice")
    else
        assert(event.value.target == nil, kind .. " must omit the target field")
    end
end
assert(#bus.events == 6, "six applied business commands must publish six command events")
assert(#audits == 6, "each command event must be audited exactly once")
for index, event in ipairs(bus.events) do
    assert(audits[index].kind == "command/event" and audits[index].data == event.value,
        "command event audit must carry the published table")
end

-- 2) status/revive 等只读或生命优先命令与未知 kind 不在命令事件范围。
for _, kind in ipairs({"status", "revive", "travel", "unknown"}) do
    command_facts.publish_event(context, {id = "cmd-" .. kind, kind = kind, source = "host", ttl = 0}, 13)
    assert(bus.count("command." .. kind) == 0, kind .. " must not publish a command event")
end
assert(#audits == 6, "out-of-scope commands must not be audited")

-- 3) 字段规范化：缺省 source 记 host，id/target 转字符串、ttl 转数字。
bus = new_bus()
audits = {}
command_facts.publish_event({events = bus}, {id = 7, kind = "move", target = 101010000,
    source = 9, ttl = "5"}, 3)
local normalized = bus.last("command.move")
assert(normalized.value.request_id == "7" and normalized.value.source == "9"
    and normalized.value.target == "101010000" and normalized.value.ttl == 5
    and normalized.value.issued_at == 3, "command event fields must be normalized")
command_facts.publish_event({events = bus}, {id = "cmd-hunt", kind = "hunt", ttl = 0}, 4)
assert(bus.last("command.hunt").value.source == "host", "missing source must default to host")
assert(bus.last("command.hunt").value.ttl == 0 and bus.last("command.hunt").value.target == nil)

-- 4) 无事件总线、发布返回空序号或发布抛错时不写审计。
local audit_count = #audits
command_facts.publish_event({}, {id = "cmd-hunt", kind = "hunt", source = "host", ttl = 0}, 1)
assert(#audits == audit_count, "missing event bus must not audit")
command_facts.publish_event({events = {publish = function() return nil end}},
    {id = "cmd-hunt", kind = "hunt", source = "host", ttl = 0}, 1)
assert(#audits == audit_count, "publish without a sequence must not audit")
command_facts.publish_event({events = {publish = function() error("bus failure") end}},
    {id = "cmd-hunt", kind = "hunt", source = "host", ttl = 0}, 1)
assert(#audits == audit_count, "publish failure must not audit")

-- 5) 持久命令状态：每 tick 发布 bot.command_state（TTL 1s），字段集合不变，
--    共享事实与审计同表，签名去重只覆盖 kind/target/request_id。
local shared = new_shared()
local memory = {}
local state_context = {shared = shared}
audits = {}
local behavior = {kind = "hunt", issued_at_ms = 1770000000000}
command_facts.publish_state(state_context, memory, behavior)
assert(#shared.published == 1 and shared.published[1].topic == "bot.command_state"
    and shared.published[1].ttl == 1000 and shared.published[1].scope == "role",
    "command state fact must be published with a 1s TTL")
local state = shared.published[1].value
assert(state.kind == "hunt" and state.issued_at_ms == 1770000000000
    and state.target == nil and state.request_id == nil and state.source == nil,
    "command state must carry kind/issued_at_ms and only present optional fields")
assert(memory.command_state_signature == "hunt|nil|nil", "command state signature changed")
assert(#audits == 1 and audits[1].kind == "command/state" and audits[1].data == state,
    "command state audit must carry the same shallow table as the shared fact")

command_facts.publish_state(state_context, memory, behavior)
assert(#shared.published == 2, "command state fact must be republished every tick")
assert(#audits == 1, "unchanged command signature must not audit again")

behavior.target, behavior.request_id, behavior.source = "Alice", "cmd-1", "cli"
command_facts.publish_state(state_context, memory, behavior)
assert(#audits == 2 and #shared.published == 3)
state = shared.published[3].value
assert(state.kind == "hunt" and state.target == "Alice" and state.request_id == "cmd-1"
    and state.source == "cli" and state.issued_at_ms == 1770000000000,
    "command state change must be projected and audited once")

behavior.source = "host"
command_facts.publish_state(state_context, memory, behavior)
assert(#shared.published == 4 and #audits == 2, "source is outside the dedupe signature")
assert(shared.published[4].value.source == "host", "the republished fact must carry the new source")

behavior.kind, behavior.target, behavior.request_id = "idle", nil, nil
command_facts.publish_state(state_context, memory, behavior)
assert(#audits == 3 and #shared.published == 5, "kind change must audit once")
for _, published in ipairs(shared.published) do
    for key, value in pairs(published.value) do
        assert(type(value) == "boolean" or type(value) == "number" or type(value) == "string",
            "command state field must be scalar: " .. tostring(key))
    end
end

-- 6) 无共享通道时静默跳过，不写签名与审计。
local before = #audits
assert(pcall(command_facts.publish_state, {}, memory, behavior) == true,
    "publish_state must tolerate a missing shared channel")
assert(#audits == before)

-- 7) 行为命令映射逐 kind：follow 带目标，hunt 清空目标，stop/stay/move 回 idle。
local kind, target = command_facts.behavior_for({kind = "follow", target = "Alice"})
assert(kind == "follow" and target == "Alice")
kind, target = command_facts.behavior_for({kind = "follow"})
assert(kind == "follow" and target == nil, "follow without target keeps a nil target")
kind, target = command_facts.behavior_for({kind = "hunt", target = "ignored"})
assert(kind == "hunt" and target == nil, "hunt must clear its target")
for _, command_kind in ipairs({"stop", "stay", "move"}) do
    kind, target = command_facts.behavior_for({kind = command_kind, target = "ignored"})
    assert(kind == "idle" and target == nil, command_kind .. " must map to idle")
end
for _, command_kind in ipairs({"status", "revive", "travel", "supply", "unknown"}) do
    assert(command_facts.behavior_for({kind = command_kind}) == nil,
        command_kind .. " must not change the behavior fact")
end

-- 8) main 接线：命令事实只经模块调用，不保留重复实现；事件发布先于 Intake 结算。
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find('local command_facts = require("legacy.lib.command_facts")', 1, true) ~= nil,
        "main must load lib.command_facts")
    assert(source:find("command_facts.publish_event(context, command, now)", 1, true) ~= nil,
        "main must publish command events through lib.command_facts")
    assert(source:find("command_facts.publish_state(context, memory, behavior)", 1, true) ~= nil,
        "main must project the command state through lib.command_facts")
    assert(source:find("command_facts.behavior_for(command)", 1, true) ~= nil,
        "main must map behavior commands through lib.command_facts")
    assert(source:find("COMMAND_EVENT_KINDS", 1, true) == nil, "main must not keep the event scope table")
    assert(source:find("publish_command_event", 1, true) == nil,
        "main must not keep a local command event implementation")
    assert(source:find('"bot.command_state"', 1, true) == nil,
        "main must not publish the command state fact directly")
    assert(source:find('"command/state"', 1, true) == nil,
        "main must not audit command state changes directly")
    assert(source:find('"command/event"', 1, true) == nil,
        "main must not audit command events directly")
    assert(source:find("local function set_behavior(kind, target, command)", 1, true) ~= nil,
        "behavior state must stay owned by main")
    local publish_at = source:find("command_facts.publish_event(context, command, now)", 1, true)
    local settle_at = source:find("intake.settle(context, command)", 1, true)
    assert(publish_at and settle_at and publish_at < settle_at,
        "command event publication must stay before Intake settlement")
end

io_module.event = old_event
print("command facts tests passed")
