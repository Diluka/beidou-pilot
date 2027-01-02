local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c:manage("rewards", "chat", "party", "travel")
c:allow("whisper")
local function record(name) return assert(load(assert(c:read(name)), name, "t", {}))() end
local function take(tier)
    local session = c.id
    c:wait(function() return c:read("reward.request") == session .. "\n" end, 3000)
    local r = record("reward.receipt.lua")
    assert(r.session == session and r.character_id == c.character.id)
    assert(r.reward == (tier and "online" or "daily") and r.tier == tier)
    assert(c:session(session).control_released and not c:session("lib.movement.executor"))
    return r
end
local function resume(result, idle)
    local previous = c.id
    if result then result.session = previous end
    c:start({ reward_resume = result, handoff_idle = idle, handoff_from = previous })
    c:advance(200)
    assert(not c:read("reward.receipt.lua"))
    return record("reward-state.lua")
end

-- 领奖必须等到窗口清空并且执行体放键。残窗期间暂存移动，更新的停止可覆盖它。
c:start()
c:advance(300)
c.shop = { open = true }
c:advance(2500)
assert(not c:read("reward.request") and c:read("state.json"):find("window_blocked"))
c.shop.open = false
local follow = c:command("follow", { target = "Alice" })
assert(take().active_request.request_id == follow)
c.dialog.focused_talk_dialog_open = true
-- 真实原生 Inbox 合同：旧主控放键后、接替主控启动前收到的停止必须只被接替者处理一次。
c.inbox = {
    {
        id = "handoff-stop",
        text = "#停止",
        bytes = 5, -- 原版密语按 CP936 计数。
        sender = "Alice",
        channel = "whisper",
        created_ms = os.time() * 1000,
    },
}
c:tick()
assert(#c.inbox == 0 and c:count("whisper") == 0 and not c:session("lib.agent.manager"))
assert(resume({ status = "claimed" }).daily == "claimed")
local handoff_reply = c:expect("whisper", 1)
c:advance(200)
assert(c:count("whisper") == 1 and handoff_reply.text:find("停止请求已受理", 1, true))
c.inbox = {
    {
        id = "handoff-stop-duplicate",
        text = "#停止",
        bytes = 5,
        sender = "Alice",
        channel = "whisper",
        created_ms = os.time() * 1000,
    },
}
c:advance(200)
assert(c:count("whisper") == 2, "下一次普通收件可处理新消息，不应重复取空档消息")
c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 95, y = 100 } }
local move = c:command("move", { move_kind = "npc", target = "拉克里斯" })
c:advance(200)
assert(not c:read("queue/rejected/" .. move), c:read("queue/rejected/" .. move))
assert(not c:read("queue/done/" .. move) and #c.held == 0, c:read("state.json"))
local stop = c:command("stop")
c:advance(200)
assert(c:read("queue/done/" .. stop))
assert(c:read("queue/rejected/" .. move) == "rejected=superseded\n")
c.dialog.focused_talk_dialog_open = false
assert(not take(10).active_request)

-- 在线时长以服务端回报为准，跨会话沿用已领档位；未决与未提交的重试规则不同。
local h = resume({ status = "rejected", reason = "insufficient_time", online_minutes = 7, claimed_tiers = {} })
assert(h.minutes == 7 and not h.online["10"])
c:tick(178000)
assert(not c:read("reward.receipt.lua"))
take(10)
h = resume({ status = "claimed", online_minutes = 79, claimed_tiers = { 10, 30 } })
assert(h.online["10"] == "claimed" and h.online["30"] == "already_claimed")
take(60)
h = resume({ status = "unknown", reason = "reward_close_unconfirmed", close_attempts = 3 })
assert(h.online["60"] == "unknown" and h.last.close_attempts == 3)
c:tick(41 * 60000)
take(120)
h = resume()
assert(h.online["120"] == "unknown" and h.last.reason == "interrupted")
c:tick(120 * 60000)
take(240)
for _, result in ipairs({
    { status = "rejected", reason = "inventory_full", online_minutes = 260, claimed_tiers = { 10, 30 } },
    { status = "unknown", reason = "script_center_not_confirmed", reward_submitted = false },
}) do
    h = resume(result)
    assert(not h.online["240"] and h.online_retry == os.time() + 300)
    c:tick(298000)
    assert(not c:read("reward.receipt.lua"))
    take(240)
end
for _, tier in ipairs({ 360, 480 }) do
    resume({ status = "claimed", online_minutes = 500, claimed_tiers = { 10, 30, 240 } })
    take(tier)
end
resume({ status = "already_claimed", online_minutes = 500, claimed_tiers = { 10, 30, 240, 360, 480 } })
c:advance(2500)
assert(c:read("state.json"):find('"status":"finished"'))
-- 跨日的未决签到不重放，也不把前一天的在线进度带入新的一天。
c:tick((2 * 86400 - 2 - (os.time() + 8 * 3600) % 86400) * 1000)
take()
c:tick(3000)
h = resume({ status = "unknown", reason = "receipt_changed" })
assert(h.daily == "unknown" and not h.minutes and not next(h.online))
c:allow("move")
local old_session = c.id
local old = c:command("move", { move_kind = "npc", target = "拉克里斯" })
c:advance(300)
assert(c:read("queue/done/" .. old), c:read("queue/rejected/" .. old))
assert(c:expect("move").keys[1] == "right")
assert(take(10).active_request.request_id == old and #c.held == 0)
-- 关窗故障待命仍需启动三个执行体，原命令收到取消回执，窗口清空后只接收新会话指令。
c.shop.open = true
resume({ status = "unknown", reason = "reward_close_unconfirmed" }, "reward")
assert(c:read("state.json"):find("window_blocked"))
assert(c:read("queue/move-results/" .. old) == "rejected=cancelled\n")
for _, module in ipairs({ "lib.agent.scheduler", "lib.movement.executor", "lib.combat.executor" }) do
    assert(c:session(module))
end
c.shop.open = false
c:advance(3500)
assert(not c:read("reward.receipt.lua") and c:read("state.json"):find('"handoff_idle":"reward"'))
local stale = c:command("move", { move_kind = "npc", target = "拉克里斯", session_id = old_session })
c:advance(300)
assert(c:read("queue/rejected/" .. stale):find("session_changed") and #c.held == 0)
local next_move = c:count("move") + 1
c:command("move", { move_kind = "npc", target = "拉克里斯" })
assert(c:expect("move", next_move).keys[1] == "right")

-- 签到交还时有对话，不应自行关窗。后续移动确实受阻时才逐层解除，不能再次签到。
c = Client.new()
c:manage("rewards", "travel")
c.shop = { open = false }
c:start(true)
take()
local closed = c.dialog
c.dialog = {
    dialog_open = true,
    script_dialog_open = true,
    focused_talk_dialog_open = true,
    focused_window = { address = "0xAB", type_name = "CUITalk" },
    dialog_address = "0xAB",
    registered_talk_count = 2,
    npc_id = 9010000,
    dialog_type = 0,
    lines = { "教程" },
    choices = {},
    buttons = { { control_id = 2, game_x = 386, game_y = 437, click_validation = "verified-observed-case" } },
}
c:write("remote-input", tostring(os.time()))
c:start({ agent_maintenance = true, reward_resume = { session = c.id, status = "unknown", reason = "dialog_changed" } })
c:advance(12000)
c:allow("npc_reply")
c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 95, y = 100 } }
local waiting = c:command("move", { move_kind = "npc", target = "拉克里斯" })
local guide = c:expect("npc_reply")
assert(guide.action == "close" and guide.npc_id == 9010000)
c:dispatch(guide)
local d = c.dialog
d.npc_id, d.registered_talk_count, d.lines = 9900001, 1, { "签到成功" }
d.dialog_address, d.focused_window.address = "0xCD", "0xCD"
d.buttons = {
    { control_id = 1, game_x = 851, game_y = 437, click_validation = "not-covered" },
    { control_id = 2, game_x = 385, game_y = 437, click_validation = "not-covered" },
}
local receipt = c:expect("npc_reply", 2)
assert(receipt.action == "close" and receipt.npc_id == 9900001 and receipt.close_page:find("0xCD", 1, true))
c:dispatch(receipt)
d.lines = { "签到成功！" }
c:advance(500)
assert(c:read("queue/done/" .. waiting) and not c:read("queue/move-results/" .. waiting))
c.dialog = closed
c:allow("move")
assert(c:expect("move").keys[1] == "right")
assert(record("reward-state.lua").daily == "unknown" and c:read("queue/done/" .. waiting) == "ok\n")

-- 签到延后不阻塞在线档位；两项重新同时到期时先签到，期间不得重复开窗。
c = Client.new()
c:manage("rewards")
c:start()
take()
local retry = resume({ status = "rejected", reason = "inventory_full" }).daily_retry
take(10)
resume({ status = "rejected", reason = "insufficient_time", online_minutes = 1, claimed_tiers = {} })
c:tick((retry - os.time() - 1) * 1000)
assert(not c:read("reward.receipt.lua"))
c:tick(300000)
take()
resume({ status = "claimed" })
take(10)

-- 已知没有宠物且未授权购买，不能每拍空占维护窗口，挤掉排在后面的签到。
c = Client.new()
c:manage("pet", "rewards")
c.character.pet_care = { character_id = c.character.id, inventory_complete = true, active_count = 0, pets = {} }
c.inventory.status, c.inventory.checksums_valid, c.inventory.items = "ok", true, {}
c:start(true)
c:advance(1200)
assert(c:read("state.json"):find("purchase_disabled", 1, true))
take()

-- 领奖结果只按角色/会话核销；换图仍记录结果，但不恢复原图任务。
do
    local changed = Client.new()
    changed:manage("rewards")
    changed:start()
    changed:wait(function() return changed:read("reward.request") == changed.id .. "\n" end, 3000)
    local previous = changed.id
    changed.world.map_id, changed.world.scene_generation = changed.world.map_id + 1, changed.world.scene_generation + 1
    changed:start({ reward_resume = { session = previous, status = "claimed" }, handoff_from = previous })
    changed:advance(200)
    assert(not changed:read("reward.receipt.lua"))
    local state = assert(load(assert(changed:read("reward-state.lua")), "reward-state", "t", {}))()
    assert(state.daily == "claimed")
end

-- 组队任务关内地图不发起领奖；即使奖励已到期也保持关闭。
do
    for _, map in ipairs({ 103000800, 922010000 }) do
        local c = Client.new()
        c:manage("rewards", "party")
        c.world.map_id = map
        c:start()
        c:advance(1500)
        assert(not c:read("reward.request"))
    end
end
assert(not c:read("agent-operation.request"))
