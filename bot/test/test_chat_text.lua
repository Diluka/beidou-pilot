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

-- tick 中数值以浮点数发布，嵌套表只能通过索引、长度和 pairs 观察。
local function readonly(value)
    if type(value) ~= "table" then return value end
    local data = {}
    for k, v in pairs(value) do data[k] = readonly(v) end
    return setmetatable({}, {
        __index = data, __len = function() return #data end, __pairs = function() return pairs(data) end,
        __newindex = function() error("不应改动观察") end, __metatable = false,
    })
end

local actor = {
    status = "ok", hp = 90.0, max_hp = 120.0, mp = 0.0, max_mp = 45.0, level = 90.0, experience = 2.0,
    mesos = 0.0, mesos_checksum_valid = true, skill_points = 3.0, skills_complete = true,
    skills = {
        ["1000"] = {name = "蜗牛投掷术", level = 1.0}, ["2001005"] = {name = "魔法双击", level = 20.0},
        ["2000000"] = {name = "魔力恢复", level = 16.0}, ["2101004"] = {name = "火焰箭", level = 30.0},
        ["2111002"] = {level = 5.0}, ["2121006"] = {level = 0.0},
    },
    buffs_status = "ok", buffs = {{label = "攻击力", stat = "WATK"}, {label = "\xd0\xe9\xc8\xf5", stat = "WEAKEN"}},
}
local inv = {
    status = "ok", checksums_valid = true, capacities = {["2"] = 24.0}, items = {
        {inventory_type = 1.0, item_id = 1472061.0, quantity = 1.0},
        {inventory_type = 2.0, item_id = 2000000.0, quantity = 20.0},
        {inventory_type = 2.0, item_id = 2030000.0, quantity = 1.0},
        {inventory_type = 2.0, item_id = 2070000.0, quantity = 0.0},
        {inventory_type = 2.0, item_id = 2330000.0, quantity = 150.0},
    },
}
local ctx = {
    chat = {info = function() return {map_name = "射手村", channel = 3.0, exp_required = 3.0} end},
    game = readonly({world = {map_id = 100000000.0}, character = actor, inventory = inv}),
}
local state = {active_request = {kind = "hunt"}}
local function answer(kind) return table.concat(chat.query(kind, ctx, state), "\n") end
local help = answer("help")
for _, name in ipairs({"位置", "状态", "技能", "帮助", "频道", "任务", "复活", "停止", "打猎"}) do
    assert(help:find("#" .. name, 1, true))
end
assert(help:find("#跟随 [角色名]", 1, true) and not help:find("#补给"))
ctx.agent_maintenance = true
assert(answer("help"):find("#补给"))
assert(answer("where") == "我在射手村（频道 3）" and answer("location") == answer("where"))
assert(answer("skills") == "1转：魔力恢复16 魔法双击20\n2转：火焰箭30\n3转：[2111002]5\n未使用技能点：3")
local status = answer("status")
for _, expected in ipairs({"狩猎", "HP 90/120 MP 0/45", "经验 2 (66.66%) 金币 0", "消耗 4/24 药品和食物 20 弹药 150",
    "buff 2 个：攻击力/WEAKEN"}) do
    assert(status:find(expected, 1, true), status)
end
ctx.chat.info = function() return {} end
assert(answer("where") == "我在map 100000000")
actor.mesos_checksum_valid, actor.skills_complete, inv.items[2].quantity = false, false, nil
ctx.game = readonly({world = {}, character = actor, inventory = inv})
assert(answer("status"):find("金币 未知") and answer("status"):find("药品和食物 未知"))
assert(answer("skills"):find("不完整"))
ctx.game = readonly({world = {}, character = {}, inventory = {status = "unavailable"}})
assert(answer("location") == "" and answer("where"):find("未知"))
assert(answer("status"):find("背包观察不可用") and answer("status"):find("buff 观察不可用"))
assert(answer("skills"):find("不完整"))

assert(#chat.parts("") == 0)
assert(#chat.parts(string.rep("字", 60)) == 1 and #chat.parts(string.rep("x", 120)) == 1)
local text = string.rep("x", 119) .. string.rep("字", 61) .. string.rep("A", 118)
local parts = chat.parts(text)
assert(#parts == 3 and parts[1] == string.rep("x", 119) and parts[2] == string.rep("字", 60))
assert(table.concat(parts) == text and utf8.len(parts[3]) == 119)
print("chat text ok")
