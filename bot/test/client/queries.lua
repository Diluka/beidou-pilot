local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("chat")
local a = c.character
a.hp, a.max_hp, a.mp, a.max_mp = 90, 120, 0, 45
a.level, a.job, a.experience, a.sp = 90, 211, 2, 3
a.mesos, a.mesos_checksum_valid = 0, true
a.skills = {
    ["1000"] = { name = "蜗牛投掷术", level = 1 },
    ["2001005"] = { name = "魔法双击", level = 20 },
    ["2000000"] = { name = "魔力恢复", level = 16 },
    ["2101004"] = { name = "火焰箭", level = 30 },
    ["2111002"] = { level = 5 },
}
a.buffs_status, a.buffs =
    "ok", { { label = "攻击力", stat = "WATK" }, { label = "\xd0\xe9\xc8\xf5", stat = "WEAKEN" } }
c.inventory.capacities = { ["2"] = 24 }
c.inventory.items = {
    { inventory_type = 2, item_id = 2000000, quantity = 20, slot = 1 },
    { inventory_type = 2, item_id = 2030000, quantity = 1, slot = 2 },
    { inventory_type = 2, item_id = 2070000, quantity = 0, slot = 3 },
    { inventory_type = 2, item_id = 2330000, quantity = 150, slot = 4 },
}
c.chat = { channel = 3, map_name = "废弃都市", exp_required = 3 }
c:allow("whisper")
c:start()
c:advance(500)
local function ask(text)
    local count = c:count("whisper")
    c.inbox = {
        {
            sender = "甲",
            id = "query" .. count,
            text = text,
            bytes = #text,
            channel = "party",
            created_ms = os.time() * 1000,
        },
    }
    c:advance(200)
    local reply = {}
    for i = count + 1, c:count("whisper") do
        local line = c.calls.whisper[i]
        assert(line.target == "甲")
        reply[#reply + 1] = line.text
    end
    return table.concat(reply, "\n")
end
local help = ask("#帮助")
for _, name in ipairs({
    "位置",
    "状态",
    "技能",
    "帮助",
    "频道",
    "任务",
    "复活",
    "停止",
    "打猎",
    "跟随 [角色名]",
}) do
    assert(help:find("#" .. name, 1, true))
end
assert(not help:find("#补给"))
assert(ask("#位置") == "我在废弃都市（频道 3）")
assert(
    ask("#技能")
        == "1转：魔力恢复16 魔法双击20\n2转：火焰箭30\n3转：[2111002]5\n未使用技能点：3"
)
local status = ask("#状态")
for _, expected in ipairs({
    "HP 90/120 MP 0/45",
    "经验 2 (66.66%) 金币 0",
    "消耗 4/24 药品和食物 20 弹药 150",
    "buff 2 个：攻击力/WEAKEN",
}) do
    assert(status:find(expected, 1, true), status)
end
c.chat = {}
a.mesos_checksum_valid, a.skills_complete, c.inventory.items[1].quantity = false, false, nil
assert(ask("#位置") == "我在map 103000000")
assert(ask("#技能"):find("不完整"))
status = ask("#状态")
assert(status:find("金币 未知") and status:find("药品和食物 未知"))
c.inventory.status, a.buffs_status = "unavailable", "unavailable"
status = ask("#状态")
assert(status:find("背包观察不可用") and status:find("buff 观察不可用"))
