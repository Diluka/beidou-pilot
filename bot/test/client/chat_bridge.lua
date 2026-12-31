-- 同拍来源仲裁和聊天桥只走真实邮箱、聊天和频道接口。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("chat", "hunt", "travel")
c:allow("skill", "whisper", "change_channel")
c.character.job, c.character.magic_origin_is_caster = 200, true
c.character.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
c.inventory.equipped = { { slot = -11, item_id = 1372016 } }
c.scene.monsters = {
    {
        object_id = 7,
        template_id = 100100,
        x = 60,
        y = 100,
        active = true,
        hp_source = "server_mob_hp",
        hp_percent = 100,
        hp_sequence = 1,
        attack_rect = { left = 48, right = 72, top = 70, bottom = 100 },
    },
}
c:start()
c:advance(500)
c:command("hunt", { id = "oldcmd", skill_id = 2001005 })
c.inbox = {
    {
        id = "chat-stop",
        text = "#停止",
        bytes = 7,
        sender = "Alice",
        channel = "whisper",
        created_ms = os.time() * 1000,
    },
}
c:tick()
assert(c:read("queue/rejected/oldcmd") == "rejected=superseded\n")
assert(c:expect("whisper").text:find("停止请求已受理", 1, true))
assert(c:read("queue/done/oldcmd") == nil)

c = Client.new()
c:manage("chat", "travel")
c:allow("whisper", "change_channel")
c.chat = { channel = 3, map_name = "射手村", exp_required = 100 }
c:start()
c:advance(500)
local expiry = (os.time() + 60) * 1000
c:write("director.conf", ("session_id=%s\nexpires_ms=%d\n"):format(c.id, expiry))
c.inbox = {
    {
        id = "original-42",
        text = "hello",
        bytes = 5,
        sender = "Alice",
        channel = "whisper",
        created_ms = os.time() * 1000,
    },
}
c:tick()
local request = c:wait(function() return c:read("director1.request") end)
assert(
    request:find('"id":"original-42"', 1, true)
        and request:find('"kind":"heard"', 1, true)
        and request:find('"sender":"Alice"', 1, true)
)
local id = assert(request:match('"id":"([^"]+)"'))
local replies = c:count("whisper")
c:write("director1.reply", "id=" .. id .. "\ntext=收到\n")
c:tick()
local reply = c:expect("whisper", replies + 1)
assert(reply.target == "Alice" and reply.text == "收到" and reply.reply_to == "original-42")
local location = c:count("whisper")
c.inbox = {
    {
        id = "chat-location",
        text = "#位置",
        bytes = 7,
        sender = "Alice",
        channel = "whisper",
        created_ms = os.time() * 1000,
    },
}
c:tick()
local where = c:expect("whisper", location + 1)
assert(where.text == "我在射手村（频道 3）")
local channel_calls = c:count("change_channel")
c.inbox = {
    {
        id = "chat-channel",
        text = "#频道 2",
        bytes = 10,
        sender = "Alice",
        channel = "whisper",
        created_ms = os.time() * 1000,
    },
}
c:tick()
local channel = c:expect("change_channel", channel_calls + 1)
assert(channel.channel == 2)
