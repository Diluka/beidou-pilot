package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- Windows/Wine 下未关闭句柄会锁住槽位文件导致 rename 失败，该行为由开发服真机
-- 验收覆盖；本离线契约测试运行在 POSIX，不验证句柄锁。
--
-- T6 域协调器接口契约：事件带 bot/域标识，外部 domain.assignment 输入作为一般
-- 总线事件进入本地仲裁；不实现协调策略，也不直接操作动作槽。覆盖开关默认关闭、
-- 槽位入站/出站、非法 envelope 拒绝、发布失败重试、两 bot 通道模拟与 main 接线。
local arbiter = require("legacy.lib.arbiter")

local ROOT = "tmp/bot-domain-test"
os.execute("rm -rf " .. ROOT)
os.execute("mkdir -p " .. ROOT .. "/domain/inbox " .. ROOT .. "/domain/outbox")
local audits = {}
local saved_io = package.loaded["lib.io"]
package.loaded["lib.io"] = {event = function(_, kind, data) audits[#audits + 1] = {kind = kind, data = data} end}
local channel = require("legacy.lib.domain_channel")

local function new_bus()
    local bus = {events = {}, cursor = 0, next_seq = 0, fail = false, topics = {}}
    function bus.publish(topic, value, options)
        if bus.fail then return nil, "publish_failed" end
        for key, field in pairs(value) do
            assert(type(field) == "string" or type(field) == "number",
                "domain event field must be scalar: " .. tostring(key))
        end
        bus.next_seq = bus.next_seq + 1
        bus.events[#bus.events + 1] = {seq = bus.next_seq, topic = topic, value = value,
            level = options and options.level}
        bus.topics[topic] = (bus.topics[topic] or 0) + 1
        return bus.next_seq
    end
    function bus.poll()
        local batch = {}
        for _, event in ipairs(bus.events) do
            if event.seq > bus.cursor then
                batch[#batch + 1] = event
                bus.cursor = event.seq
            end
        end
        return {events = batch, next = bus.cursor}
    end
    function bus.count(topic)
        return bus.topics[topic] or 0
    end
    function bus.last(topic)
        for index = #bus.events, 1, -1 do
            if bus.events[index].topic == topic then return bus.events[index] end
        end
    end
    return bus
end

local function write_file(path, text)
    local file = assert(io.open(path, "wb"))
    assert(file:write(text))
    assert(file:close())
end

local function read_file(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
end

local function context(root, bus, script_id)
    return {state = {bot_root = root}, tick = {script_id = script_id or "bot-b", time = 1}, events = bus}
end

local function assignment_text(id, overrides)
    local fields = {
        domain_id = "alpha",
        origin_bot_id = "bot-a",
        assignment_id = id,
        kind = "hunt",
        target = "101010000",
        issued_at_ms = "1796000000000",
        ttl_ms = "30000",
    }
    for key, value in pairs(overrides or {}) do
        if value == false then fields[key] = nil else fields[key] = value end
    end
    local lines = {}
    local order = {"domain_id", "origin_bot_id", "assignment_id", "kind", "target", "issued_at_ms", "ttl_ms"}
    for _, key in ipairs(order) do
        if fields[key] ~= nil then lines[#lines + 1] = key .. "=" .. fields[key] end
    end
    for key, value in pairs(fields) do
        local known = false
        for _, ordered in ipairs(order) do if ordered == key then known = true break end end
        if not known then lines[#lines + 1] = key .. "=" .. tostring(value) end
    end
    return table.concat(lines, "\n") .. "\n"
end

-- 1) 默认关闭：没有配置开关时零影响，不读不发布。
do
    local bus = new_bus()
    local processed, reason = channel.poll(context(ROOT .. "/missing", bus))
    assert(processed == 0 and reason == "disabled", "domain channel must be disabled by default")
    assert(#bus.events == 0)
end

-- 2) 入站：合法 assignment 作为一般事件发布，带 bot/域标识并留下审计。
local bus = new_bus()
write_file(ROOT .. "/config.conf", "domain_channel=1\n")
write_file(ROOT .. "/domain/inbox/slot1.assignment", assignment_text("a-1"))
local ctx = context(ROOT, bus)
local processed, reason = channel.poll(ctx)
assert(processed == 1 and reason == nil, "valid assignment must be processed")
local event = assert(bus.last("domain.assignment"))
assert(event.value.domain_id == "alpha" and event.value.origin_bot_id == "bot-a"
    and event.value.assignment_id == "a-1" and event.value.kind == "hunt"
    and event.value.target == "101010000" and event.value.issued_at_ms == 1796000000000
    and event.value.ttl_ms == 30000 and event.value.local_bot_id == "bot-b",
    "domain assignment event must carry bot/domain identity")
assert(read_file(ROOT .. "/domain/inbox/slot1.assignment") == nil
    and read_file(ROOT .. "/domain/inbox/slot1.assignment.processing") == nil,
    "accepted slot must be consumed")
local assignment_audit = 0
for _, entry in ipairs(audits) do
    if entry.kind == "domain/assignment" and entry.data.assignment_id == "a-1" then
        assignment_audit = assignment_audit + 1
    end
end
assert(assignment_audit == 1, "accepted assignment must be audited once")
assert(channel.poll(ctx) == 0 and bus.count("domain.assignment") == 1, "consumed slot must not republish")

-- 3) 非法 envelope：未知字段/缺字段/非法数值整条拒绝，不发布事件。
for index, overrides in ipairs({
    {unknown_field = "x"},
    {issued_at_ms = false},
    {issued_at_ms = "1.5"},
    {domain_id = "bad id!"},
    {kind = ""},
    {ttl_ms = "999999999"},
}) do
    local slot = ROOT .. "/domain/inbox/slot" .. (index + 1) .. ".assignment"
    write_file(slot, assignment_text("bad-" .. index, overrides))
end
local before = bus.count("domain.assignment")
processed, reason = channel.poll(ctx)
assert(processed == 0 and reason ~= nil, "invalid assignments must be rejected")
assert(bus.count("domain.assignment") == before, "rejected assignment must not publish an event")
local rejected = 0
for _, entry in ipairs(audits) do
    if entry.kind == "domain/assignment_rejected" then rejected = rejected + 1 end
end
assert(rejected == 6, "each invalid assignment must be audited once")

-- 4) 事件发布失败：processing 保留并在恢复后恰好发布一次（至少一次投递）。
bus.fail = true
write_file(ROOT .. "/domain/inbox/slot1.assignment", assignment_text("retry-1"))
processed, reason = channel.poll(ctx)
assert(processed == 0 and reason == "publish_failed", "publish failure must be reported")
assert(read_file(ROOT .. "/domain/inbox/slot1.assignment.processing") ~= nil,
    "failed assignment must stay for retry")
bus.fail = false
processed = channel.poll(ctx)
assert(processed == 1 and bus.count("domain.assignment") == before + 1, "retry must publish once")
assert(read_file(ROOT .. "/domain/inbox/slot1.assignment.processing") == nil)

-- 5) 出站：本地域事件发布到总线并写入外部桥可读槽位；槽位满只记错误。
local outbox_bus = new_bus()
local outbox_ctx = context(ROOT, outbox_bus, "bot-a")
local ok, value = channel.publish(outbox_ctx, {domain_id = "alpha", bot_id = "bot-a",
    event = "assignment", ref = "r-1", payload = "opaque"})
assert(ok and value.domain_id == "alpha" and value.bot_id == "bot-a"
    and value.event == "assignment" and value.ref == "r-1" and value.payload == "opaque")
local outbound = assert(outbox_bus.last("domain.event"))
assert(outbound.value.bot_id == "bot-a" and outbound.value.local_bot_id == "bot-a")
local slot = read_file(ROOT .. "/domain/outbox/slot1.event")
assert(slot and slot:find("domain_id=alpha", 1, true) and slot:find("bot_id=bot-a", 1, true)
    and slot:find("event=assignment", 1, true) and slot:find("ref=r-1", 1, true),
    "outbound event must be written to an external-bridge slot")
assert(channel.publish(outbox_ctx, {domain_id = "alpha", bot_id = "bot-a", event = "status"}) == true)
assert(read_file(ROOT .. "/domain/outbox/slot2.event") ~= nil, "next outbox slot must be used")
for _ = 1, 6 do
    assert(channel.publish(outbox_ctx, {domain_id = "alpha", bot_id = "bot-a", event = "status"}) == true)
end
assert(channel.publish(outbox_ctx, {domain_id = "alpha", bot_id = "bot-a", event = "status"}) == true,
    "full outbox must not break the caller")
local full_error = false
for _, entry in ipairs(audits) do
    if entry.kind == "domain/channel_error" and entry.data.reason == "outbox_full" then full_error = true end
end
assert(full_error, "full outbox must be audited")
assert(channel.publish(outbox_ctx, {domain_id = "bad id", bot_id = "bot-a", event = "x"}) == false,
    "invalid outbound domain id must be rejected")

-- 6) 两 bot 通道模拟：A 的出站槽内容经外部桥写入 B 的入站槽，B 作为一般事件接收；
--    本地仲裁状态不被域级输入直接改写。
os.execute("mkdir -p " .. ROOT .. "/bot-b/domain/inbox")
write_file(ROOT .. "/bot-b/config.conf", "domain_channel=1\n")
-- 外部桥负责把出站事件映射成目标 bot 的 assignment 输入（映射策略属于后续
-- 协调器设计）；这里只模拟身份字段的搬运。
local outbox_text = read_file(ROOT .. "/domain/outbox/slot1.event")
local out_domain = outbox_text:match("domain_id=([^\n]+)")
local out_bot = outbox_text:match("bot_id=([^\n]+)")
write_file(ROOT .. "/bot-b/domain/inbox/slot1.assignment",
    "domain_id=" .. out_domain .. "\norigin_bot_id=" .. out_bot
    .. "\nassignment_id=relay-1\nkind=assignment\ntarget=101010000\nissued_at_ms=1796000000100\n")
local bot_b_bus = new_bus()
local bot_b_ctx = context(ROOT .. "/bot-b", bot_b_bus)
processed = channel.poll(bot_b_ctx)
assert(processed == 1)
local relayed = assert(bot_b_bus.last("domain.assignment"))
assert(relayed.value.domain_id == "alpha" and relayed.value.origin_bot_id == "bot-a"
    and relayed.value.local_bot_id == "bot-b", "relayed event must keep origin and local bot identity")
local controller = {tick = {index = 1, time = 1}, state = {}, events = bot_b_bus}
local arbiter_ok = arbiter.step(controller)
assert(arbiter_ok == true and controller.state.arbiter.holder == nil and controller.state.arbiter.urgent == nil,
    "domain assignment must enter the local bus without taking an action slot")

-- 7) main 接线：在主控仲裁 poll 之前读取域通道，异常只记事件。
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    local require_at = source:find('require("legacy.lib.domain_channel")', 1, true)
    local poll_at = source:find("domain_channel.poll", 1, true)
    local arbiter_at = source:find("pcall(arbiter.step", 1, true)
    assert(require_at ~= nil and poll_at ~= nil and arbiter_at ~= nil and poll_at < arbiter_at,
        "main must poll the domain channel before local arbitration")
end

package.loaded["lib.io"] = saved_io
os.execute("rm -rf " .. ROOT)
print("domain channel contract ok")
