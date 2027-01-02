local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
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
-- 刀飞停在废都退场图，没有目标。即使完整托管、对话一直在前台或失焦，主控都应保持待命。
do
    local bot = Client.new()
    bot:enter(103000890, -667, 153)
    bot:manage("party", "travel", "coordination", "chat", "quest", "hunt", "rewards", "potions", "pet")
    bot.shop = { open = false }
    bot:start(true)
    bot:advance(500)
    bot.dialog, d.npc_id = d, 9020002
    for _, focused in ipairs({ true, false }) do
        d.focused_talk_dialog_open = focused
        local status = bot:command("status")
        bot:advance(12000)
        assert(bot:read("queue/done/" .. status) and bot:session(bot.id).status == "running")
        assert(bot:read("state.json"):find('"kind":"idle"') and not bot:read("state.json"):find('"dialog_recovery"'))
    end
    d.npc_id, d.focused_talk_dialog_open = 9000040, true
end

local function walk_to_npc(bot, x)
    bot.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = x or 95, y = 100 } }
    return bot:command("move", { move_kind = "npc", target = "拉克里斯" })
end

-- 已到达和跟随驻足，虽然有指令，也没有动作被挡住。目标离开才需要解除阻塞。
do
    local bot = Client.new()
    bot:manage("party", "travel")
    bot.shop = { open = false }
    bot:start(true)
    bot:advance(500)
    bot.dialog = d
    local id = walk_to_npc(bot, 10)
    bot:wait(function() return bot:read("queue/move-results/" .. id) == "ok\n" end)
    bot.scene.players = { { name = "Alice", character_id = 15, x = 10, y = 100 } }
    bot:command("follow", { target = "Alice" })
    bot:advance(12000)
    assert(bot:read("targets.json"):find('"phase":"holding"'))
    bot.scene.players[1].x = 95
    bot:allow("npc_reply")
    local reply = bot:expect("npc_reply")
    assert(reply.action == "close" and bot:read("events.jsonl"):find('"purpose":"movement"'))
    bot:dispatch(reply)
    bot.scene.players[1].x = 10
    bot:advance(12000)
    assert(bot:read("targets.json"):find('"phase":"holding"') and bot:session(bot.id).status == "running")
end

local c = Client.new()
local closed = c.dialog
c.shop = { open = false }
c:start(true)
c:advance(500)
-- 有移动需求且已授权才尝试恢复，撤权时只结算已提交的关窗。
c.dialog = d
d.script_dialog_open = false
c:advance(2000)
c:manage("party")
c:allow("npc_reply")
walk_to_npc(c)
local first = c:expect("npc_reply")
c:manage()
c:advance(200)
assert(c:count("release") == 0)
c:dispatch(first)
assert(c:expect("release").token == first.token)
c:advance(3500)
assert(c:count("npc_reply") == 1)
c:manage("party")
-- 失焦或正在交易时不提交。只有焦点时也可以结束，远控标记与布局标签都不是关窗许可。
d.script_dialog_open, d.focused_window.address = nil, "0x105"
c:advance(1500)
assert(c:read("state.json"):find("dialog_unverified"))
d.focused_window.address, d.button_layout_validation, c.shop.open = d.dialog_address, "unknown", true
c:advance(1500)
assert(c:count("npc_reply") == 1)
c.shop.open = false
c:write("remote-input", tostring(os.time()))
local call = c:expect("npc_reply", 2)
assert(call.action == "close" and call.npc_id == d.npc_id and call.close_page:find(d.dialog_address, 1, true))
c:dispatch(call)
assert(c:expect("release", 2).token == call.token)
-- 派发不等于关窗。观察缺失也不能恢复；保留最后收到的跟随目标。
c:command("stop")
c:advance(12000)
assert(c:read("state.json"):find('"kind":"idle"'))
c.scene.players = { { name = "Alice", character_id = 15, x = 95, y = 100 } }
local follow = c:command("follow", { target = "Alice" })
c:dispatch(c:expect("npc_reply", 3))
c:advance(500)
assert(c:read("queue/done/" .. follow) == "ok\n")
c.dialog = { dialog_open = false }
c:advance(500)
assert(c:read("state.json"):find("dialog_unverified"))
c.scene.players = { { name = "Alice", character_id = 15, x = 95, y = 100 } }
c.dialog = closed
c:allow("move")
assert(c:expect("move").keys[1] == "right")
c:wait(function() return c:read("state.json"):find('"phase":"closed"') end)

-- 更新中断不是持续失焦。即使第一拍仍失焦，下一拍关窗后也能执行已排队的移动。
for _, gap in ipairs({ "pause", "unready", "rejected" }) do
    local bot = Client.new()
    local normal = bot.dialog
    bot:manage("party")
    bot:allow("move", "npc_reply")
    bot.shop = { open = false }
    bot.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 95, y = 100 } }
    bot:start(true)
    bot:advance(500)
    bot.dialog, d.focused_talk_dialog_open = d, gap == "rejected"
    bot:advance(500)
    local id = bot:command("move", { move_kind = "npc", target = "拉克里斯" })
    if gap == "unready" then
        bot.world.ready = false
        bot:advance(11000)
        bot.world.ready = true
    elseif gap == "rejected" then
        -- 三次提交都在按下前被拒，长帧期间没有三次关窗生效的观察。
        for i, reason in ipairs({ "native_input_held", "native_input_held", "npc_button_unavailable" }) do
            bot:reject(bot:expect("npc_reply", i), reason)
            bot:tick(4000)
            bot:tick(6000)
        end
    end
    bot:tick(11000)
    assert(bot:session(bot.id).status == "running", gap)
    bot.dialog = normal
    assert(bot:expect("move").keys[1] == "right")
    assert(bot:read("queue/done/" .. id) == "ok\n" and not bot:read("queue/rejected/" .. id))
end

-- 关窗无效或无法定位焦点都不能无限等。旧移动要拿到终态，工作台才能接手重启。
for _, focused in ipairs({ true, false }) do
    c = Client.new()
    c:manage("party")
    c.shop = { open = false }
    c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 95, y = 100 } }
    c:start(true)
    c:advance(500)
    c.dialog = d
    d.focused_talk_dialog_open = focused
    c:allow("npc_reply")
    local move = walk_to_npc(c)
    if focused then
        for i = 1, 3 do
            local attempt = c:expect("npc_reply", i, 3000)
            assert(attempt.action == "close")
            c:dispatch(attempt)
            assert(c:expect("release", i).token == attempt.token)
        end
    end
    c:advance(focused and 3000 or 11000)
    assert(c:count("npc_reply") == (focused and 3 or 0))
    assert(c:read("queue/done/" .. move) and c:read("queue/move-results/" .. move) == "rejected=dialog_blocked\n")
    local ended = c:session(c.id)
    assert(ended.status == "completed" and ended.return_reason == "dialog_blocked" and ended.control_released)
    assert(not c:session("lib.movement.executor") and #c.held == 0)
end

-- 同一窗口持续可见，每拍正常。即使第一次确已派发，此后持续拒绝也不能永久挂起。
for _, first_sent in ipairs({ false, true }) do
    local bot = Client.new()
    bot:manage("party")
    bot:allow("npc_reply")
    bot.shop = { open = false }
    bot:start(true)
    bot:advance(500)
    bot.dialog, d.focused_talk_dialog_open = d, true
    walk_to_npc(bot)
    for i = 1, 5 do
        local call = bot:expect("npc_reply", i, 3000)
        if i == 1 and first_sent then
            bot:dispatch(call)
        else
            bot:reject(call, "native_input_held")
        end
    end
    bot:advance(3000)
    local ended = bot:session(bot.id)
    assert(ended.return_reason == "dialog_blocked" and ended.control_released and #bot.held == 0)
end

-- 废都执行者让出不属于自己的对话，原局继续领题，不重启执行者，也不关闭题目页。
do
    local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")
    local bot = kpq.enter({ maintenance = true })
    bot.shop = { open = false }
    local before = bot.dialog
    d.focused_talk_dialog_open = true
    bot.dialog = d
    local action = bot:expect("npc_reply", 1, 3000)
    assert(action.action == "close" and action.session_id == bot.id)
    local worker = bot:session("lib.kpq.run").id
    bot:dispatch(action)
    bot.dialog = before
    local talk = bot:expect("npc_talk")
    assert(talk.session_id == worker and talk.npc_id == 9020001)
    bot:dispatch(talk)
    bot.dialog = {
        dialog_open = true,
        dialog_address = "0xAA",
        npc_id = talk.npc_id,
        focused_talk_dialog_open = true,
        focused_window = { address = "0xAA", type_name = "CUITalk" },
        lines = { "收集与飞侠首次转职所需最低敏捷（DEX）相同数量的通行证。" },
        buttons = { { control_id = 8193, game_x = 827, game_y = 406, width = 46, height = 18 }, d.buttons[1] },
    }
    local reply = bot:expect("npc_reply", 2)
    assert(reply.action == "next" and reply.session_id == worker)
end

-- 加点事务不会因为放槽就生成关窗需求。直到移动被阻塞才处理。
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
c:advance(1500)
assert(c:read("growth-ap.receipt.lua") and c:count("auto_ap") == 1 and c:count("npc_reply") == 0)
c:advance(3000)
c:allow("npc_reply")
walk_to_npc(c)
local reply = c:expect("npc_reply")
assert(c:expect("release").token == c.calls.auto_ap[1].token)
assert(reply.action == "close" and reply.npc_id == 1010001 and reply.close_page:find("0xBB", 1, true))
c:dispatch(reply)
c:command("stop")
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

local function center()
    local bot = Client.new()
    bot:manage("travel", "paid_travel")
    bot.world.instance_id = "mock-client"
    bot.terrain.portals = { { index = 3, name = "east", x = 60, y = 110, target_map_id = 101000000, type = 2 } }
    bot.shop = { open = false }
    bot:start(true)
    bot:advance(500)
    bot.dialog = {
        dialog_open = true,
        npc_id = 9900001,
        dialog_type = 4,
        dialog_address = "0x104",
        focused_window = { address = "0x104", type_name = "CUITalk" },
        focused_talk_dialog_open = true,
        registered_talk_count = 1,
        lines = { "欢迎来到 BeiDou 脚本中心" },
        choices = { { link_id = 61, text = "超级传送" }, { link_id = 71, text = "超级传送" } },
        buttons = d.buttons,
    }
    return bot
end

local function reward_dialog()
    local bot = center()
    local page = bot.dialog
    page.camera_viewport = { left = 0, top = 0, right = 800, bottom = 600 }
    page.game_rect = { left = 100, top = 50, right = 600, bottom = 300 }
    page.lines = { "在线奖励" }
    page.choices = {
        { link_id = 2, text = "在线奖励", game_rect = { left = 150, top = 180, right = 260, bottom = 202 } },
    }
    page.buttons = { { control_id = 2, game_x = 180, game_y = 110, width = 46, height = 18 } }
    bot:allow("npc_reply")
    walk_to_npc(bot)
    return bot, page
end

-- 原生在准入或按下前发现页面瞬变，明确没有按下。阻塞期限内同窗稳定后应按新页结束。
for _, stage in ipairs({ "admission", "before_down", "blocked" }) do
    local bot, page = reward_dialog()
    if stage == "admission" then bot.deny = { npc_reply = "npc_page_mismatch" } end
    local start, rejected = bot.now, 0
    while bot.now - start < (stage == "blocked" and 12000 or 9000) do
        bot:tick()
        if bot:count("npc_reply") > rejected then
            rejected = rejected + 1
            local attempt = bot.calls.npc_reply[rejected]
            assert(attempt.action == "close" and attempt.npc_id == page.npc_id)
            if stage ~= "admission" then bot:reject(attempt, "npc_page_mismatch") end
            if stage == "blocked" then page.buttons[1].game_x = page.buttons[1].game_x + 1 end
        end
    end
    assert(rejected > 1)
    if stage == "blocked" then
        local ended = bot:session(bot.id)
        assert(ended.return_reason == "dialog_blocked" and ended.control_released)
    else
        bot.deny = nil
        page.buttons[1].game_x = 385
        local close = bot:expect("npc_reply", rejected + 1, 1500)
        assert(close.action == "close" and close.close_page:find("[2,385,110,46,18]", 1, true))
        bot:dispatch(close)
        bot:allow("move")
        bot.dialog = closed
        bot:advance(500)
        assert(bot:session(bot.id).status == "running" and bot:read("state.json"):find('"phase":"closed"'))
    end
end

-- 仅凭拒绝原因或重排不能提前补点。异会话、回执未知、派发过、未重排、缺读及换窗失焦都要等待。
for _, case in ipairs({ "foreign", "unknown", "sent", "same", "missing", "focus" }) do
    local bot, page = reward_dialog()
    local call = bot:expect("npc_reply")
    bot:feedback(call, {
        reason = case == "sent" and "npc_reply_dispatched" or "npc_page_mismatch",
        session_id = case == "foreign" and "other" or bot.id,
        dispatched = case == "sent",
        effect = (case == "unknown" or case == "sent") and "unknown" or "rejected",
    })
    assert(bot:expect("release", 1, 2500).token == call.token)
    if case ~= "same" then page.buttons[1].game_x = 385 end
    if case == "missing" then page.buttons = nil end
    if case == "focus" then page.focused_window.address = "0x105" end
    bot:advance(1500)
    assert(bot:count("npc_reply") == 1, case)
end

-- 菜单与命令同拍，或先打开页面再发命令。查路慢于收件周期也不能先关窗。
for _, page in ipairs({ "home", "category", "town" }) do
    local bot = center()
    local menu = bot.dialog
    if page == "category" then
        menu.registered_talk_count, menu.script_dialog_open = 0, true
        menu.lines = { "您想去哪里呢？" }
        menu.choices = {
            { link_id = 0, text = "BOSS地图" },
            { link_id = 1, text = "练级地图" },
            { link_id = 2, text = "城镇地图" },
            { link_id = 3, text = "活动跳跳坐牢地图" },
        }
    elseif page == "town" then
        menu.lines = { "魔法密林（消耗8百金币）" }
        menu.choices = { { link_id = 2, text = "魔法密林    （消耗8百金币）" } }
    end
    if page ~= "home" then bot:advance(12000) end
    local id = bot:command("move", { move_kind = "map", target = 101000000 })
    local header = bot:wait(function() return bot:read("agent-routes.request") end)
    bot:advance(1200)
    bot:write("agent-routes.result", header .. "G\t101000000\nT\t101000000\t800\ttown\nend\n")
    bot:wait(function() return bot:read("agent-operation.request") == bot.id .. "\n" end)
    local ended = bot:session(bot.id)
    local out = ended.return_value
    assert(ended.control_released and #bot.held == 0 and bot:count("npc_reply") == 0)
    assert(out.resume.id == id and out.operation.kind == "teleport" and out.operation.destination == 101000000)
end

-- 只读查路不要求关窗。路线不存在时，原来的 NPC 页面一直保留。
do
    local bot = center()
    bot.dialog = d
    local id = bot:command("move", { move_kind = "map", target = 101000000 })
    local header = bot:wait(function() return bot:read("agent-routes.request") end)
    bot:advance(1000)
    bot:write("agent-routes.result", header .. "G\t101000000\nend\n")
    bot:wait(function() return bot:read("queue/move-results/" .. id) end)
    assert(bot:read("queue/move-results/" .. id):find("no_route"))
end

-- 其他业务页、同名的另一入口、未授权或已经开始关窗都不能交给传送。
for _, case in ipairs({ "reward", "wrong_link", "disabled", "dispatched" }) do
    local bot = center()
    if case == "reward" then
        bot.dialog.lines, bot.dialog.choices = { "在线奖励" }, d.choices
    elseif case == "wrong_link" then
        bot.dialog.choices[2] = nil
    elseif case == "disabled" then
        bot:manage("travel")
    end
    if case == "dispatched" then
        walk_to_npc(bot)
    else
        bot:command("move", { move_kind = "map", target = 101000000 })
        local header = bot:wait(function() return bot:read("agent-routes.request") end)
        bot:write("agent-routes.result", header .. "G\t101000000\nL\t103000000\t101000000\teast\t60,110\t\nend\n")
    end
    bot:allow("npc_reply")
    local close = bot:expect("npc_reply")
    assert(close.action == "close")
    bot:dispatch(close)
    if case == "dispatched" then bot:command("move", { move_kind = "map", target = 101000000 }) end
    assert(bot:expect("release").token == close.token)
    bot:advance(500)
    assert(not bot:read("agent-operation.request"), case)
end

-- 最优路线走普通门时才关窗。等待中已到目的地，不用再处理新场景对话。
for _, arrived in ipairs({ false, true }) do
    local bot = center()
    local id = bot:command("move", { move_kind = "map", target = 101000000 })
    local header = bot:wait(function() return bot:read("agent-routes.request") end)
    local route = "G\t101000000\nL\t103000000\t101000000\teast\t60,110\t\nend\n"
    bot:write("agent-routes.result", header .. route)
    bot:allow("npc_reply")
    local close = bot:expect("npc_reply")
    assert(close.action == "close" and not bot:read("agent-operation.request"))
    bot:dispatch(close)
    if arrived then
        bot:expect("release")
        bot:enter(101000000, 50, 100)
        bot.dialog = d
        bot:advance(12000)
        assert(bot:read("queue/move-results/" .. id) == "ok\n" and bot:session(bot.id).status == "running")
        assert(bot:read("state.json"):find('"kind":"idle"'))
        goto continue
    end
    bot.dialog = closed
    bot:allow("move")
    local next_header = bot:wait(function()
        local current = bot:read("agent-routes.request")
        return current ~= header and current
    end)
    bot:write("agent-routes.result", next_header .. route)
    assert(bot:expect("move").keys[1] == "right" and bot:count("npc_reply") == 1)
    ::continue::
end
