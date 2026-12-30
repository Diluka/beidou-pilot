package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local chat = require("lib.agent.chat_text")

local function parse(text, config, channel, bytes)
    return chat.parse({channel = channel or "whisper", sender = "甲", text = text, bytes = bytes or #text,
        created_ms = 12345678}, config)
end

for name, action in pairs({
    ["位置"] = "where", WHERE = "where", ["状态"] = "status", state = "status", ["帮助"] = "help",
    ["技能"] = "skills", skill = "skills", ["补给"] = "supply", restock = "supply", ["复活"] = "revive",
    ["频道"] = "channel", ["任务"] = "quest", task = "quest", FOLLOW = "follow",
    ["跟随"] = "follow", ["打猎"] = "hunt", ["停止"] = "stop", ["停下"] = "stop", stay = "stop",
}) do
    local found, arg, invalid = parse("#" .. name, nil, "party")
    assert(found == action and arg == "" and not invalid, name)
end
local config = "\u{feff}# 全局别名\r\n\r\nrevive=复活,救我\r\nquest=查任务,LOOK"
local action, arg, invalid = parse("#Look  \tA B任务 \t", config)
assert(action == "quest" and arg == "A B任务" and not invalid)
assert(parse("#救我", config) == "revive" and parse("#救我") == "unknown")
assert(parse("#where", config) == "where" and parse("#在哪") == "unknown")
for _, bad in ipairs({
    "revive=follow", "foo=x", "revive=", "where=,x", "stop=a,,b", "skills=x,", "stop=a,A", "stop=a\nstop=b",
    "stop=HELLO", "hunt=空 格", "stop=#hi", "stop=a=b", "quest=\xff", "#\0", "#" .. string.rep("x", 8192),
}) do
    local source = "help=hello\n" .. bad
    local fallback, _, failed = parse("#hello", source)
    assert(failed and fallback == "unknown" and parse("#帮助", source) == "help", bad)
end

local shared = "summon=到这\nfollow=跟我\nstop=别走"
local follow, name, bad = parse("#跟我\t 小明  ", shared)
assert(follow == "follow" and name == "小明" and not bad and parse("#别走", shared) == "stop")
for _, command in ipairs({"#过来", "#come", "#summon", "#到这"}) do assert(parse(command, shared) == "unknown") end

local question = string.rep("哈", 18) .. "在哪"
assert(parse(question, nil, "whisper", 40) == "location")
assert(parse(question .. "?", nil, "whisper", 41) == nil)
assert(parse("Which Map?") == "location" and parse("你在哪儿", nil, "party") == nil)
assert(parse("跟随我") == nil and parse(" #打猎") == nil)

assert(#chat.parts("") == 0)
assert(#chat.parts(string.rep("字", 60)) == 1 and #chat.parts(string.rep("x", 120)) == 1)
local text = string.rep("x", 119) .. string.rep("字", 61) .. string.rep("A", 118)
local parts = chat.parts(text)
assert(#parts == 3 and parts[1] == string.rep("x", 119) and parts[2] == string.rep("字", 60))
assert(table.concat(parts) == text and utf8.len(parts[3]) == 119)
print("chat text ok")
