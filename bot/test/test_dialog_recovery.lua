-- 主控从普通托管或领奖后待命恢复；只替换客户端的观察、键鼠反馈和时钟。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local manager = require("lib.agent.manager")
local protocol = require("lib.agent.protocol")
local recovery = require("lib.agent.dialog_recovery")
local root = assert(arg[1])
assert(os.execute("mkdir -p " .. root .. "/queue/done " .. root .. "/queue/rejected"))
local function write(name, data)
    local file = assert(io.open(root .. "/" .. name, "w"))
    assert(file:write(data))
    assert(file:close())
end
write("config.conf", "target_job=112\nmanage_rewards=0\nmanage_pet=0\nmanage_equip=0\nmanage_restock=0\n")
local function command(id, kind, target)
    write("queue/slot1.cmd", "id=" .. id .. "\nkind=" .. kind .. "\nttl=0\nsource=host\n"
        .. (target and "target=" .. target .. "\n" or ""))
end
local function dialog(address, npc)
    return {dialog_open = true, npc_id = npc or 9900001, dialog_type = npc and 0 or 4,
        dialog_address = address, focused_window = {address = address, type_name = "CUITalk"}, focused_talk_dialog_open = true,
        registered_talk_count = npc and 1 or 0, script_dialog_open = not npc, lines = {"测试对话"},
        button_layout_validation = "observed-cases-verified", choices = npc and {} or {{link_id = 2, text = "在线奖励"}},
        buttons = {{control_id = 2, game_x = 180, game_y = 110, click_validation = npc and "verified-observed-case" or "not-covered"}}}
end
local closed = {focused_talk_dialog_open = false, registered_talk_dialog_open = false, script_dialog_open = false}
local now, released, attempts, stops = 0, true, {}, 0
os.time = function() return 1800000000 + math.floor(now) end
local facts, slot = {}, {}
local game = {
    world = {ready = true, map_id = 100000000, scene_generation = 1},
    character = {id = 10, name = "Bot", job = 112, level = 120, hp = 100, max_hp = 100, x = 30, y = 10},
    scene = {players_complete = true, players = {{name = "Alice", character_id = 15, x = 600, y = 10}}},
    dialog = closed, shop = {open = false},
    player = {
        npc_reply = function(id, action, address)
            assert(action == "close")
            attempts[#attempts + 1] = {id = id, address = address}
            slot = {input_action = "npc_reply", session_id = "manager", feedback_session_id = "manager", dispatched = true}
            return true
        end,
        status = function() return {slots = {transaction = slot}} end,
        stop = function(scope) assert(scope == "owned"); stops = stops + 1 end,
    },
}
local ctx = {
    agent_maintenance = true, state = {bot_root = root}, plugin_root = "bot", plugin_package_root = "bot",
    game = game, tick = {time = 0, script_id = "manager", session_status = function()
        return {status = "running", control_released = released}
    end},
    shared = {publish = function(k, v) facts[k] = v; return true end,
        read = function(k) if facts[k] then return {value = facts[k]} end end},
    events = {publish = function() end}, plugins = {start = function(id) return id end},
}
local state = manager.new()
local function step(time)
    now, ctx.tick.time = time, time
    assert(manager.step(ctx, state))
    return facts["agent.goal.request"], ctx.state.dialog_recovery
end

-- 不要求有领奖上下文。目标被挡住时仍可停止、替换，远控活动和未放键期间不能抢关。
command("first", "follow", "Alice")
assert(step(1).target == "Alice")
game.dialog = dialog("0xAA")
write("remote-input", tostring(os.time()))
assert(step(2).kind == "maintenance" and ctx.state.dialog_recovery.reason == "remote_input")
assert(not protocol.active_time(ctx))
command("second", "follow", "Bob")
step(15)
assert(not state.active_request and state.pending_command.target == "Bob" and #attempts == 0)
step(16)
released = false
step(17)
assert(ctx.state.dialog_recovery.reason == "release_pending" and #attempts == 0)
released = true
game.dialog = dialog("0xBB", 1010001)
step(18)
assert(#attempts == 0)
command("third", "follow", "Alice")
step(19)
assert(#attempts == 1 and attempts[1].address == "0xBB" and attempts[1].id == 1010001)
step(19.2)
assert(stops == 1 and ctx.state.dialog_recovery.phase == "verifying")
game.dialog = {dialog_open = false}
assert(step(19.4).kind == "maintenance") -- 缺失观察不能当作已关。
game.dialog = closed
local request, report = step(20)
assert(report.phase == "closed" and request.target == "Alice" and state.active_request.request_id == "third")
assert(protocol.active_time(ctx) and not state.recovery)

-- 找人有自己的实际截止时间：阻塞后重查，不使用过期答复，也不取消已派发的跨图段。
game.scene.players = {}
step(20.1)
step(21.2)
local query = assert(state.follow.query)
game.dialog = dialog("0xAC")
step(21.3)
assert(query.closed and not state.follow.query)
game.scene.players = {{name = "Alice", character_id = 15, x = 600, y = 10}}

-- 没有安全的取消按钮、焦点变化、存在交易或专用会话时均不点。
game.dialog = dialog("0xCC")
game.dialog.buttons[1].control_id = 6
step(22); step(25)
game.dialog.buttons[1].control_id = 2
game.dialog.focused_window.address = "0xDD"
step(26); step(29)
game.dialog.focused_window.address = "0xCC"
game.dialog.button_layout_validation = "unknown"
step(29.5)
assert(not state.recovery.can_close)
game.dialog.button_layout_validation = "observed-cases-verified"
game.shop.open = true
step(30); step(34)
game.shop.open = false
state.kpq = {}
recovery.step(ctx, state, game.world)
assert(not state.recovery and #attempts == 1)
state.kpq = nil
command("stop", "stop")
step(35); step(36)
assert(not state.active_request and #attempts == 2)
write("remote-input", tostring(os.time()))
step(36.1)
assert(stops == 2 and ctx.state.dialog_recovery.reason == "remote_input")
game.dialog = closed
assert(step(37).kind == "idle")

-- 业务关窗失败后即使没有新指令也尝试恢复；派发不等于关闭，持续失败退让后再复核。
ctx.handoff_idle, game.dialog = "reward", dialog("0xEE")
step(60); step(61); step(61.2); step(64); step(64.2); step(67); step(67.2)
assert(#attempts == 5 and ctx.state.dialog_recovery.attempts == 3)
command("late", "follow", "Alice")
assert(step(90).kind == "maintenance" and #attempts == 5)
assert(not state.active_request and state.pending_command.target == "Alice")
game.dialog = closed
assert(step(91).target == "Alice" and not state.rewards.window_blocked)
assert(ctx.state.dialog_recovery.phase == "closed")

-- 交接待命不启动探索说明流程；停止优先，后续被窗口阻挡的移动不能覆盖它。
game.dialog = dialog("0xFF", 9000066)
game.dialog.script_dialog_open, game.dialog.choices = false, {}
command("stop-first", "stop")
write("queue/slot2.cmd", "id=blocked-move\nkind=move\nmove_kind=map\ntarget=200\nsession_id=manager\ncharacter_id=10\nttl=0\nsource=host\ncreated_ms=1\n")
step(92)
assert(not state.pending_command and os.remove(root .. "/queue/rejected/blocked-move"))
write("queue/slot2.cmd", "id=last-stop\nkind=stop\nsession_id=manager\ncharacter_id=10\nttl=0\nsource=host\ncreated_ms=2\n")
step(93)
assert(not state.pending_command and os.remove(root .. "/queue/done/last-stop"))
assert(not state.active_request and #attempts == 6 and attempts[6].id == 9000066)
game.dialog = closed
assert(step(94).kind == "idle" and not state.follow)

-- 登录宠物维护关闭时，不以引导 NPC 编号永久让出。过期的路线和未派发用卷重新规划。
ctx.handoff_idle, ctx.agent_login = nil, true
game.dialog = dialog("0x100", 9010000)
local worker = state.maintenance
local route = {path = root .. "/agent-routes"}
worker.query, worker.plan, worker.scroll = route, {}, {sent = false}
step(95); step(96)
assert(#attempts == 7 and attempts[7].id == 9010000)
assert(route.reason == "route_cancelled" and not worker.query and not worker.plan and not worker.scroll)
game.dialog = closed
step(97)

-- 人工阅读说明页期间不能被专用的 dismiss_notice 抢关。
write("remote-input", tostring(os.time()))
game.dialog = dialog("0x101", 9000066)
game.dialog.script_dialog_open, game.dialog.choices = false, {}
step(98); step(100)
assert(not worker.job and not worker.handoff and ctx.state.dialog_recovery.reason == "remote_input")
game.dialog = closed
step(101)

-- 加点和关窗共用 transaction，先让原状态机取回执并放槽，再允许取消对话。
for _, pending in ipairs({state.profession.ap.ap_guard, state.profession.sp.skill_allocator}) do
    local before, time = #attempts, now + 20
    pending.pending = {character_id = 10, job = 112, scene_generation = 1, requested_at = time}
    game.dialog = dialog("0x102")
    step(time); step(time + 2.1)
    assert(not pending.pending and pending.unknown and not state.recovery and #attempts == before)
    step(time + 3); step(time + 4)
    assert(#attempts == before + 1)
    game.dialog, pending.unknown = closed, nil
    step(time + 5)
end

-- 远控换图后撤掉旧图点位；新的有效跟随不会被上一笔领奖的原图约束取消。
game.dialog = dialog("0x103")
state.active_request = {kind = "navigate", request_id = "old-point", x = 2, y = 10}
step(160)
game.world.scene_generation = 2
step(161)
assert(not state.active_request)
state.rewards.check_window = {map = game.world.map_id, generation = 1}
state.rewards.resume = {kind = "follow", target = "Bob"}
command("new-on-map", "follow", "Alice")
step(162)
game.dialog = closed
assert(step(163).target == "Alice")

-- 德烈菜单只存在于焦点窗口；脚本信号明确为 false 和暂时无法观察不能混为一谈。
game.dialog = dialog("0x104")
game.dialog.npc_id, game.dialog.script_dialog_open = 9000040, nil
step(164); step(166)
assert(ctx.state.dialog_recovery.reason == "dialog_unverified")
game.dialog.script_dialog_open = false
step(167); step(168)
assert(attempts[#attempts].id == 9000040 and attempts[#attempts].address == "0x104")
game.dialog = closed
assert(step(169).target == "Alice")

-- 领奖后续启恰好读到旧换装收据：核对已领的列表残留，关窗和跟随不能互相等。
do
    local before = #attempts
    local fp = ("a"):rep(32)
    write("equipment.receipt.lua", require("lib.serialize")({character_id = 10, scene_generation = 1,
        slot = 1, destination_slot = -11, fingerprint = fp, item_id = 1452000,
        object_ref = "eq1|old|run|10|1|1|1|" .. fp .. "|abc"}))
    state = manager.new()
    ctx.state = {bot_root = root}
    step(170)
    state.maintenance.gear.state = require("lib.equipment").new(root)
    local pending = assert(state.maintenance.gear.state.pending)
    assert(not pending.started)
    game.dialog = dialog("0x105")
    game.dialog.lines = {"已领【30分钟】在线奖励"}
    state.rewards.check_window = {map = game.world.map_id, generation = game.world.scene_generation}
    command("after-reward", "follow", "Alice")
    assert(step(171).kind == "maintenance" and state.rewards.window_blocked)
    assert(not state.active_request and state.pending_command.id == "after-reward")
    step(172)
    assert(#attempts == before + 1 and attempts[#attempts].address == "0x105")
    assert(state.maintenance.gear.state.pending == pending)
    game.dialog = closed
    assert(step(173).target == "Alice" and not state.rewards.window_blocked)
    -- 当前会话真正发起的换装仍持有事务，不能抢关。
    game.dialog = dialog("0x106")
    pending.started = 174
    state.maintenance.gear.state.pending = pending
    recovery.step(ctx, state, game.world)
    assert(not state.recovery and #attempts == before + 1)
end

-- 关店时只有随本次交接带回的认领件可继续。原槽同毫秒新到的停止必须在恢复首拍胜出。
game.dialog = closed
ctx.handoff_from = "previous"
local function resume(id)
    state, ctx.state = manager.new(), {bot_root = root}
    ctx.agent_resume = {character_id = 10, previous_session = "previous", operation = {kind = "shop_close", npc_id = 11},
        resume = {kind = "supply", target = game.world.map_id, npc = 11, interrupt = "superseded", pending_id = id},
        result = {ok = true, map_id = game.world.map_id, scene_generation = game.world.scene_generation}}
end
local function host(file, id, kind, session, fields)
    write("queue/" .. file, "id=" .. id .. "\nkind=" .. kind .. "\nsource=host\nttl=0\ncreated_ms=500\nsession_id="
        .. session .. "\ncharacter_id=10\n" .. (fields or ""))
end
resume("carried")
host("slot1.processing", "carried", "follow", "previous", "target=Alice\n")
host("slot1.cmd", "late-stop", "stop", "previous")
host("slot2.processing", "unrelated", "follow", "previous", "target=Bob\n")
step(180)
assert(os.remove(root .. "/queue/done/late-stop") and os.remove(root .. "/queue/rejected/carried"))
assert(os.remove(root .. "/queue/rejected/unrelated"))
assert(step(181).kind == "idle" and not state.follow)
resume("wait-next")
host("pending.processing", "wait-next", "follow", "previous", "target=Alice\n")
host("slot1.cmd", "wrong-session", "stop", "unrelated")
write("queue/slot2.cmd", "id=wrong-actor\nkind=stay\nsource=cli\nttl=0\nsession_id=previous\ncharacter_id=12\n")
step(182)
assert(os.remove(root .. "/queue/rejected/wrong-session") and os.remove(root .. "/queue/rejected/wrong-actor"))
assert(step(183).target == "Alice" and os.remove(root .. "/queue/done/wait-next"))
local point = "move_kind=platform\ntarget=1\nmap_id=100000000\nscene_generation=2\n"
game.shop.open = true
host("slot1.cmd", "this-scene", "move", "previous", point)
assert(step(184).kind == "maintenance" and state.pending_command.id == "this-scene")
game.shop.open, game.world.scene_generation = false, 3
step(185)
local rejected = assert(io.open(root .. "/queue/rejected/this-scene"))
assert(rejected:read("l") == "rejected=scene_changed" and not state.active_request)
rejected:close()
ctx.handoff_from, ctx.agent_resume = nil, nil
host("slot1.cmd", "ordinary-restart", "follow", "previous", "target=Alice\n")
assert(step(186).kind == "idle" and os.remove(root .. "/queue/rejected/ordinary-restart"))
print("dialog recovery tests passed")
