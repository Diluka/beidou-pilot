-- 入队、原生实发、回传发布分别取证；不把入队当成已发。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local log = "director-lua.log"
local c

local function start()
    c = Client.new()
    c:manage("chat")
    c.character.party = { status = "joined", id = 37, generation = 6, member_ids = { 42, 102 }, leader_id = 102 }
    c:start()
    c:advance(500)
    c:write("director.conf", ("session_id=%s\nexpires_ms=%d\n"):format(c.id, (os.time() + 60) * 1000))
end

local function message(id, channel)
    return {
        id = id,
        channel = channel or "whisper",
        party_generation = 6,
        sender = "Alice",
        text = "secret",
        bytes = 6,
        created_ms = os.time() * 1000,
    }
end

local function receipt(id, channel)
    local m = message("sent-private", channel)
    m.source, m.reply_to, m.target = "director", id, "Alice"
    return m
end

local function prepare(m, text)
    c.inbox = { m }
    c:wait(function() return c:read("director1.request") end)
    if text then c:write("director1.reply", "id=" .. m.id .. "\ntext=" .. text .. "\n") end
end

local function expect(id, channel, events)
    local data = assert(c:read(log))
    local actual = {}
    for line in data:gmatch("([^\n]+)\n") do
        local ms, session, original, kind, code = line:match("^(%d+000) (%w+) ([%w_-]+) (%a+) (lua_[a-z_]+ [0-8])$")
        assert(ms and #ms == 13 and session == c.id and kind == channel and original == id, data)
        actual[#actual + 1] = code
    end
    assert(data:sub(-1) == "\n" and table.concat(actual, ",") == events, data)
end

local matched = "lua_read 1,lua_matched 1,"
local accepted = matched .. "lua_validated 1,lua_queued 1"
start()
c:allow("whisper")
prepare(message("chat_42"), "私密回复")
local reply = c:expect("whisper")
assert(reply.target == "Alice" and reply.source == "director" and reply.reply_to == "chat_42")
expect("chat_42", "whisper", accepted)
local ordinary = receipt("not-director")
ordinary.source = "command"
c.sent = { ordinary, receipt("chat_42"), receipt("untrusted id\n") }
c:wait(function() return c:read("director2.request") end)
assert(c:read("director2.request"):find('"reply_to":"chat_42"', 1, true))
c:advance(1100)
expect("chat_42", "whisper", accepted .. ",lua_receipt 0,lua_published 2")
assert(c:count("whisper") == 1)

start()
prepare(message("chat_43"))
c:write("director1.reply", "id=untrusted\ntext=secret\n")
c:advance(700)
assert(c:read("director1.request"))
c:write("director1.reply", "id=chat_43\ntext=#停止\n")
c:advance(700)
expect("chat_43", "whisper", "lua_read 1,lua_id_mismatch 1," .. matched .. "lua_invalid_reply 1")

start()
local invalid = message("chat_44")
invalid.sender = string.rep("X", 65) -- 由正式 TickRuntime 在入队时拒绝。
prepare(invalid, "hello")
c:advance(1200)
expect("chat_44", "whisper", matched .. "lua_validated 1,lua_invalid_target 1")

start()
prepare(message("chat_45", "party"), "hello")
c.character.party.generation = 7
c:advance(700)
expect("chat_45", "party", matched .. "lua_party_changed 1")

start()
prepare(message("chat_46"), "hello")
c:tick(21000)
c:advance(200)
expect("chat_46", "whisper", matched .. "lua_expired 1")
prepare(message("silent"))
c:tick(21000)
c:advance(200)
assert(not c:read("director1.request"))
expect("chat_46", "whisper", matched .. "lua_expired 1")

start()
c:write("director.conf", ("session_id=%s\nexpires_ms=1\n"):format(c.id))
c.sent = { receipt("chat_47", "party") }
c:advance(500)
expect("chat_47", "party", "lua_receipt 0,lua_lease_invalid 0")

for _, taken in ipairs({ false, true }) do
    start()
    c.sent = { receipt("chat_clear", "party") }
    c:wait(function() return c:read("director1.request") end)
    if taken then assert(os.remove("/work/bot/director1.request")) end
    c.character.party.generation = 7
    c:advance(700)
    assert(not c:read("director1.request"))
    local removal = taken and "" or ",lua_removed 1,lua_party_changed 1"
    expect("chat_clear", "party", "lua_receipt 0,lua_published 1" .. removal)
end

start()
prepare(message("chat_session"), "hello")
c:write("director.conf", ("session_id=other\nexpires_ms=%d\n"):format((os.time() + 60) * 1000))
c:advance(700)
expect("chat_session", "whisper", matched .. "lua_session_changed 1")

start()
local future = receipt("chat_future")
future.created_ms = future.created_ms + 5000
c.sent = { future }
c:advance(700)
expect("chat_future", "whisper", "lua_receipt 0,lua_future 0")

start()
prepare(message("chat_signal", "party"), "废都准备报名，请队员确认等级。")
c:advance(700)
expect("chat_signal", "party", matched .. "lua_party_signal 1")

start()
for i = 1, 8 do
    c.inbox[i] = message("heard_" .. i)
end
c.sent = { receipt("chat_48"), receipt("chat_49") }
c:advance(700)
local batch = assert(c:read(log)):gsub("%d+000 " .. c.id .. " ", "")
assert(
    batch
        == "chat_48 whisper lua_receipt 0\nchat_49 whisper lua_receipt 0\n"
            .. "chat_48 whisper lua_slots_full 0\nchat_49 whisper lua_batch_stopped 0\n",
    batch
)

-- 用隔离工作台里的空目录占住文件位置，分别触发回传写失败和日志写失败。
start()
assert(os.rename("/work/bot/quest", "/work/bot/director1.request.tmp"))
c.sent = { receipt("chat_50") }
c:advance(700)
expect("chat_50", "whisper", "lua_receipt 0,lua_write_failed 1")

start()
c:allow("party")
assert(os.rename("/work/bot/quest", "/work/bot/" .. log))
prepare(message("chat_51", "party"), "hello")
assert(c:expect("party").reply_to == "chat_51")
c.sent = { receipt("chat_51", "party") }
c:wait(function() return c:read("director1.request") end)
assert(c:read("director1.request"):find('"reply_to":"chat_51"', 1, true))

start()
local full = string.rep("x", 128 * 1024)
c:write(log, full)
c:write(log .. ".1", "old")
c.sent = { receipt("chat_52", "party") }
c:advance(500)
assert(c:read(log .. ".1") == full)
expect("chat_52", "party", "lua_receipt 0,lua_published 1")
