package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.3 R1f/R1b 命令事件契约：命令获得应用窗口并应用成功后，主控发布恰好一条
-- command.<kind> 总线事件（浅层标量，含 kind/target/request_id/source/issued_at/ttl），
-- 同时写 command/event 审计；status、被拒绝、superseded/expired 的命令不发布。
-- R2 切片 6 起实现收口在 lib.command_facts（模块契约见 test_command_facts.lua）。
local io_module = require("lib.io")
local old_open, old_poll, old_publish, old_event, old_move_result =
    io.open, io_module.poll, io_module.publish, io_module.event, io_module.move_result
local events, commands = {}, {}
local bus = {events = {}, next_seq = 0}
function bus.publish(topic, value, options)
    for key, field in pairs(value) do
        assert(type(field) == "boolean" or type(field) == "number" or type(field) == "string",
            "command event payload field must be scalar: " .. tostring(key))
    end
    bus.next_seq = bus.next_seq + 1
    bus.events[#bus.events + 1] = {seq = bus.next_seq, topic = topic, value = value,
        level = options and options.level}
    return bus.next_seq
end
function bus.poll() return {events = {}, next = 0} end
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

io.open = function(path, mode)
    if path == "/test/plan.conf" then return {read = function() return "" end, close = function() end} end
    if path == "/test/config.conf" then
        return {read = function() return "external_intake=0\n" end, close = function() end,
            lines = function()
                local done = false
                return function()
                    if done then return nil end
                    done = true
                    return "external_intake=0"
                end
            end}
    end
    return old_open(path, mode)
end
io_module.poll = function() local result = commands; commands = {}; return result end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events + 1] = {kind = kind, data = data}; return true end
io_module.move_result = function() return true end

local fixture = dofile("bot/test/fixtures/synthetic.lua")
local player = {
    status = function() return {slots = {transaction = {}}, held = {}} end,
    stop = function() return true end, move = function() return true end, skill = function() return true end,
    jump = function() return true end, pickup = function() return true end, use_item = function() return true end,
    attack = function() return true end, equip = function() return true end, revive = function() return true end,
}
local ctx = {
    tick = {time = 0, index = 1, script_id = "controller", control_release_pending = true,
        session_status = function() return {status = "running", control_released = true} end},
    state = {bot_root = "/test", started_at = 0, last_poll = nil,
        bot = { behavior_kind = "idle", player = player,
            config = {metrics_enabled = 0, resident_equipment_enabled = 0,
                resident_ap_enabled = 0, resident_sp_enabled = 0, hp_item = 0, mp_item = 0}}},
    events = bus,
    shared = {read = function() return nil end,
        publish = function() return true end},
    scene = {terrain = {status = "available", navigation = fixture.navigation}},
    game = {
        player = player,
        character = {id = 7, x = 20, y = 100, on_ground = true, action_idle = true,
            hp = 100, max_hp = 100, mp = 100, max_mp = 100},
        world = {ready = true, map_id = fixture.map_id, scene_generation = 1},
        scene = {players = {}, monsters = {}, drops = {}},
        inventory = {status = "ok", items = {}},
    },
}
ctx.state.bot.bot_root = "/test"
ctx.state.bot_root = "/test"
-- R5：主控只以插件主机托管形态运行，业务会话身份来自 bot.sessions 事实。
local hosted = dofile("bot/legacy/test/fixtures/hosted.lua")
hosted.install(ctx, {sessions = {idle = "idle-session", navigate = "navigate-session",
    follow = "follow-session", hunt = "hunt-session"}})
local file = assert(io.open("bot/legacy/main.lua"))
local tick = assert(load(file:read("*a") .. "\nreturn main", "bot/legacy/main.lua"))()
file:close()

local function receipt(id)
    for _, command in ipairs(ctx.state.receipt_outbox or {}) do
        if command.id == id then return command end
    end
end

-- 1) 应用成功的 hunt 命令发布恰好一条 command.hunt 事件并写审计。
tick(ctx)
commands = {{id = "cmd-hunt", kind = "hunt", _ok = true, source = "host"}}
ctx.tick.time = 1
tick(ctx)
local hunt_event = bus.last("command.hunt")
assert(hunt_event ~= nil and bus.count("command.hunt") == 1,
    "applied command must publish exactly one command.<kind> event: bus=" .. #bus.events
        .. " receipt=" .. tostring(receipt("cmd-hunt") and receipt("cmd-hunt")._reason)
        .. " mode=" .. tostring(mode_of(ctx.state.bot)) .. " last=" .. tostring(ctx.state.bot.last_command)
        .. " pending=" .. tostring((ctx.state.receipt_outbox or {})[1] and (ctx.state.receipt_outbox[1].id or "")
            ) .. " intake=" .. tostring(require("legacy.lib.intake").enabled(ctx)))
assert(hunt_event.value.kind == "hunt" and hunt_event.value.request_id == "cmd-hunt"
    and hunt_event.value.source == "host" and hunt_event.value.issued_at == 1
    and hunt_event.value.ttl == 0, "command event must carry shallow scalar fields")
assert(hunt_event.value.target == nil, "commands without target must omit the field")
local hunt_audit = 0
for _, event in ipairs(events) do
    if event.kind == "command/event" and event.data.request_id == "cmd-hunt" then hunt_audit = hunt_audit + 1 end
end
assert(hunt_audit == 1, "applied command event must be audited once")
assert(receipt("cmd-hunt") ~= nil, "applied command must still produce its receipt")

-- 2) status 不在命令事件范围内；被拒绝的 move 也不发布事件。
local before = bus.count("command.move")
commands = {{id = "cmd-status", kind = "status", _ok = true, source = "host"}}
ctx.tick.time = 2
tick(ctx)
assert(bus.count("command.status") == 0, "status must not publish a command event")
ctx.state.bot.supply_inflight = "test-supply"
commands = {{id = "cmd-move", kind = "move", _ok = true, source = "host",
    move_kind = "map", target = tostring(fixture.map_id)}}
ctx.tick.time = 3
tick(ctx)
ctx.state.bot.supply_inflight = nil
assert(bus.count("command.move") == before and receipt("cmd-move")._reason == "supply_busy",
    "rejected command must not publish a command event")

-- 3) stop 回执改由仲裁释放 + 会话放键确认：native 释放未决时不回执。
commands = {{id = "cmd-stop", kind = "stop", _ok = true, source = "cli",
    session_id = "controller", character_id = "7", created_ms = os.time() * 1000, ttl = 40}}
ctx.tick.time = 4
tick(ctx)
assert(receipt("cmd-stop") == nil and ctx.state.primary_idle_request ~= nil,
    "stop must wait for native release confirmation")
local stop_event = bus.last("command.stop")
assert(stop_event ~= nil and stop_event.value.request_id == "cmd-stop",
    "applied stop must publish its command event once")
ctx.tick.control_release_pending = false
ctx.tick.time = 5
tick(ctx)
assert(receipt("cmd-stop") ~= nil and receipt("cmd-stop")._ok and not ctx.state.primary_idle_request,
    "stop must acknowledge once the release is confirmed")
assert(bus.count("command.stop") == 1, "command event must not repeat while the receipt waits")

-- 4) 实现收口（R2 切片 6）：命令事件经 lib.command_facts 发布，main 不保留本地
--    实现；逐 kind 字段细节见 test_command_facts.lua。
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find("command_facts.publish_event(context, command, now)", 1, true) ~= nil,
        "main must publish command events through lib.command_facts")
    assert(source:find("publish_command_event", 1, true) == nil,
        "main must not keep a local command event implementation")
end

io.open, io_module.poll, io_module.publish, io_module.event, io_module.move_result =
    old_open, old_poll, old_publish, old_event, old_move_result
print("command event contract ok")
