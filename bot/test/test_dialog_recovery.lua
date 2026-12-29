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
        dialog_address = address, focused_window = {address = address}, focused_talk_dialog_open = true,
        registered_talk_count = 1, lines = {"测试对话"}, buttons = {{control_id = 2, game_x = 180, game_y = 110}}}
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
            slot = {input_action = "npc_reply", feedback_session_id = "manager", dispatched = true}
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
assert(state.active_request.target == "Bob" and #attempts == 0)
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
assert(state.active_request.target == "Alice")
game.dialog = closed
assert(step(91).target == "Alice" and not state.rewards.window_blocked)
assert(ctx.state.dialog_recovery.phase == "closed")
print("dialog recovery tests passed")
