local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("chat", "party", "travel")
c:allow("whisper", "move")
c.character.party = { status = "joined", id = 27, generation = 3, member_ids = { 42, 7 }, leader_id = 7 }
local alice = { name = "Alice", character_id = 7, x = 25, y = 100 }
local bob = { name = "Bob", character_id = 8, x = 95, y = 100 }
c.scene.players = { alice, bob }
c:start()
c:advance(500)
local function ask(line, expected, channel)
    local index = c:count("whisper") + 1
    c.inbox = {
        {
            id = "chat_" .. index,
            text = line,
            bytes = #line,
            sender = "Alice",
            channel = channel or "whisper",
            party_generation = channel and 3,
            created_ms = os.time() * 1000,
        },
    }
    local reply = c:expect("whisper", index)
    assert(reply.target == "Alice" and reply.text:find(expected, 1, true), reply.text)
end
local function lookup()
    local request = c:wait(function() return c:read("follow-find.request") end)
    assert(request == c:read("follow-find.active") and request:match("^id=[%w_-]+\ntarget=Bob\n$"))
    assert(os.remove("/work/bot/follow-find.request"))
    return request
end
ask("#跟随 Bot", "不能跟随自己")
ask("#跟随 Alice Bob", "用法")
ask("#跟随", "跟随请求已受理：Alice")
assert(c:read("state.json"):find('"activity":{"kind":"follow","phase":"active"}', 1, true))
c:advance(500)
assert(c:count("move") == 0)
ask("#状态", "跟随 Alice")
c:advance(200)
ask("#follow Bob", "跟随请求已受理：Bob", "party")
assert(c:expect("move").keys[1] == "right")
c.scene.players, c.scene.players_complete = { alice }, false
assert(#c:expect("move", 2).keys == 0)
c:advance(1400)
assert(c:read("state.json"):find('"activity":{"kind":"follow","phase":"wait"}', 1, true))
assert(not c:read("follow-find.active"))
c.scene.players_complete = true
local stale = lookup()
ask("#停止", "停止请求已受理")
assert(c:read("state.json"):find('"activity":{"kind":"idle","phase":"idle"}', 1, true))
assert(not c:read("follow-find.active"))
c:write("follow-find.result", stale .. "status=timeout_or_offline\n")
ask("#跟随 Bob", "跟随请求已受理：Bob")
local header = lookup()
assert(header ~= stale)
c.scene.players_complete = false
c:advance(100)
assert(c:read("follow-find.active") == header, "名单缺样不能撤销已发的查询")
c.scene.players_complete = true
c:advance(1200)
assert(not c:read("follow-find.request") and c:read("follow-find.active") == header)
c:write("follow-find.result", header:gsub("Bob", "Other") .. "status=same_map\n")
c:advance(300)
assert(c:read("follow-find.active") == header)
local receipt = "status=located\nfrom=103000000\ngoal=103010000\n"
c:write("follow-find.result", (header .. receipt):gsub("\n", "\r\n"))
local route = c:wait(function() return c:read("agent-routes.request") end)
assert(not c:read("follow-find.active") and route:find("103010000", 1, true))
ask("#停止", "停止请求已受理")
assert(not c:read("agent-routes.request"))

for _, case in ipairs({
    { "status=different_channel\n", "不在同一频道" },
    { "status=cash_shop\n", "目标在商城" },
    { "status=itc\n", "目标在交易中心" },
    { "status=busy\n", "已有找人请求" },
    { "status=timeout_or_offline\n", "查找超时或角色离线" },
    { "status=uncertain\n", "上次查找结果尚未确认" },
    { "status=located\n", "invalid_find_response" },
    { receipt .. "goal=1\n", "invalid_find_response" },
    { receipt:gsub("103000000", "1"), "invalid_find_response" },
    { receipt:gsub("103010000", "103000000"), "invalid_find_response" },
    { receipt:gsub("103010000", "999999999"), "invalid_find_response" },
}) do
    ask("#跟随 Bob", "跟随请求已受理：Bob")
    local request = lookup()
    c:write("follow-find.result", request .. case[1])
    local failure = c:expect("whisper", c:count("whisper") + 1)
    assert(failure.target == "Alice" and failure.text:find("已停止跟随 Bob：" .. case[2], 1, true), failure.text)
    assert(not c:read("follow-find.active") and not c:read("agent-routes.request"))
end
c.scene.players = { bob }
ask("#跟随 Bob", "跟随请求已受理：Bob")
c:expect("move", 3)
bob.character_id = 99
assert(c:expect("whisper", c:count("whisper") + 1).text:find("目标身份不符"))
assert(#c:expect("move", 4).keys == 0)

-- 原生已回信，主控恢复回调时已过找人期限。只能继续等同图实况，不能沿用旧异图定位。
ask("#跟随 Bob", "跟随请求已受理：Bob")
c:advance(200)
assert(c.held[1] == "right")
c.scene.players = {}
local late = lookup()
c:advance(7000)
c:write("follow-find.result", late .. "status=same_map\n")
c:tick(3100)
assert(#c.held == 0 and not c:read("follow-find.active") and not c:read("agent-routes.request"))
c.scene.players = { bob }
c:advance(300)
assert(c.held[1] == "right", "晚读同图回信后应按当前可见的玩家继续跟随")
ask("#停止", "停止请求已受理")
c.scene.players = {}
for _, result in ipairs({ receipt, "status=same_map\n" }) do
    ask("#跟随 Bob", "跟随请求已受理：Bob")
    local request = lookup()
    local next_reply = c:count("whisper") + 1
    c:advance(7000)
    c:write("follow-find.result", (result == receipt and request or late) .. result)
    c:tick(3100)
    assert(c:expect("whisper", next_reply).text:find("已停止跟随 Bob：查找超时"))
    assert(not c:read("follow-find.active") and not c:read("agent-routes.request"))
end
