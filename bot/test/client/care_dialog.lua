local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
local closed = c.dialog
local d = {
    dialog_open = true,
    npc_id = 9000040,
    dialog_type = 4,
    dialog_address = "0x104",
    focused_window = { address = "0x104", type_name = "CUITalk" },
    focused_talk_dialog_open = true,
    registered_talk_count = 0,
    lines = { "测试对话" },
    choices = { { link_id = 2, text = "在线奖励" } },
    button_layout_validation = "observed-cases-verified",
    buttons = { { control_id = 2, game_x = 180, game_y = 110, click_validation = "not-covered" } },
}
c.shop = { open = false }
c:start(true)
c:advance(500)
-- 未授权时不收起玩家正在使用的对话。开启后才尝试恢复，撤权时只结算已提交的关窗。
c.dialog = d
d.script_dialog_open = false
c:advance(2000)
c:manage("party")
c:allow("npc_reply")
local first = c:expect("npc_reply")
c:manage()
c:advance(200)
assert(c:count("release") == 0)
c:dispatch(first)
assert(c:expect("release").token == first.token)
c:advance(3500)
assert(c:count("npc_reply") == 1)
c:manage("party")
d.script_dialog_open = nil
-- 仅有焦点窗口时，脚本信号缺失和明确关闭是不同事实。焦点、按钮、交易和远控都要复核。
c:advance(1500)
assert(c:read("state.json"):find("dialog_unverified"))
d.script_dialog_open, d.buttons[1].control_id = false, 6
c:advance(1500)
d.buttons[1].control_id, d.focused_window.address = 2, "0x105"
c:advance(1500)
d.focused_window.address, d.button_layout_validation = d.dialog_address, "unknown"
c:advance(1500)
d.button_layout_validation, c.shop.open = "observed-cases-verified", true
c:advance(1500)
c.shop.open = false
c:write("remote-input", tostring(os.time()))
c:advance(1500)
assert(c:read("state.json"):find("remote_input"))
c:write("remote-input", "0")
c:advance(900)
for i = 2, 4 do
    local call = c:expect("npc_reply", i, 3000)
    assert(call.action == "close" and call.npc_id == d.npc_id and call.close_page:find(d.dialog_address, 1, true))
    c:dispatch(call)
    assert(c:expect("release", i).token == call.token)
end
-- 派发不等于关窗。三次失败后退让，观察缺失也不能恢复；保留最后收到的跟随目标。
c:advance(5000)
assert(c:count("npc_reply") == 4 and c:read("state.json"):find("verifying"))
c:command("stop")
c:advance(200)
local follow = c:command("follow", { target = "Alice" })
c:advance(500)
assert(c:read("queue/done/" .. follow) == "ok\n")
c.dialog = { dialog_open = false }
c:advance(500)
assert(c:read("state.json"):find("dialog_unverified"))
c.scene.players = { { name = "Alice", character_id = 15, x = 95, y = 100 } }
c.dialog = closed
c:allow("move")
assert(c:expect("move").keys[1] == "right")
assert(c:read("state.json"):find('"phase":"closed"'))

-- 原生事务槽由加点占用时，晚到的普通对话不能抢关。超时放槽后再核对新页面。
c = Client.new()
c:manage("ap")
c.shop = { open = false }
local actor = c.character
actor.str, actor.dex, actor.int, actor.luk, actor.ap = 12, 5, 4, 4, 5
c:allow("auto_ap")
c:start(true)
c:dispatch(c:expect("auto_ap"))
c.dialog = {
    dialog_open = true,
    npc_id = 1010001,
    dialog_type = 0,
    dialog_address = "0xBB",
    focused_window = { address = "0xBB", type_name = "CUITalk" },
    focused_talk_dialog_open = true,
    registered_talk_count = 1,
    script_dialog_open = false,
    lines = { "普通对话" },
    choices = {},
    buttons = { { control_id = 2, game_x = 180, game_y = 110, click_validation = "verified-observed-case" } },
}
c:advance(2200)
assert(c:read("growth-ap.receipt.lua") and c:count("auto_ap") == 1)
c:allow("npc_reply")
local reply = c:expect("npc_reply")
assert(reply.action == "close" and reply.npc_id == 1010001 and reply.close_page:find("0xBB", 1, true))
c:dispatch(reply)
c.dialog = closed
c:advance(500)
assert(c:read("growth-ap.receipt.lua") and c:count("auto_ap") == 1)
c:cancel()
c:advance(200)
c:manage()
actor.str, actor.ap = 16, 0
c:start()
c:advance(500)
assert(c:read("growth-ap.receipt.lua"))
actor.str = 17
c:advance(500)
assert(not c:read("growth-ap.receipt.lua") and c:count("auto_ap") == 1)
