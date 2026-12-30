package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local manager = require("lib.agent.manager")
local receipt = require("lib.profession.growth_receipt")
local root = "tmp/bot-reward-test"
assert(os.execute("mkdir -p " .. root .. "/queue/done " .. root .. "/queue/rejected " .. root .. "/queue/move-results"))
local path, wake, ledger = root .. "/reward.receipt.lua", root .. "/reward.request", root .. "/reward-state.lua"
os.remove(path)
os.remove(wake)
os.remove(ledger)
local function configure(text)
    local file = assert(io.open(root .. "/config.conf", "w"))
    assert(file:write("target_job=112\n", text))
    assert(file:close())
end
configure("")

local clock, midnight = os.time, 20000 * 86400 - 8 * 3600
local now = midnight + 3600
os.time = function() return now end
local actor = {id = 12, job = 112, level = 120, hp = 100, ap = 0, sp = 0, x = 20, y = 50}
local stops, released, active = {}, false, nil
local ctx = {
    plugin_root = "bot", plugin_package_root = "bot",
    game = {character = actor, world = {ready = true, map_id = 104000000, scene_generation = 4}},
    tick = {time = 1, session_status = function(id)
        return {status = stops[id] and "cancelled" or "running", control_released = released}
    end},
    plugins = {
        start = function(id) return id end,
        stop = function(id, reason)
            assert(not stops[id] and reason == "reward")
            stops[id] = true
            return true
        end,
    },
    events = {publish = function() end},
    shared = {read = function() end, publish = function(topic, value)
        if topic == "agent.goal.request" then active = value end
        return true
    end},
}
local state, sequence = nil, 0
local function start(result)
    if result then result.session = ctx.tick.script_id end
    ctx.reward_resume = result
    sequence = sequence + 1
    ctx.tick.script_id, ctx.state = string.format("%032x", sequence), {bot_root = root}
    active, state, stops, released = nil, manager.new(), {}, false
    local started = manager.step(ctx, state)
    assert(started and not next(stops))
    if ctx.handoff_idle then assert(started == true) end -- 宿主将进度表视为启动完成，不能提前返回。
    return ctx.state.rewards_report
end
local function take(tier)
    assert(manager.step(ctx, state) and next(stops) and not receipt.load(path))
    assert(manager.step(ctx, state) and not io.open(wake))
    released = true
    local request, reason = manager.step(ctx, state)
    assert(reason == "reward_handoff" and request.done and request.character_id == actor.id)
    assert(request.reward == (tier and "online" or "daily") and request.tier == tier)
    assert(not request.history and not request.active_request and receipt.load(path).session == ctx.tick.script_id)
    local file = assert(io.open(wake))
    assert(file:read("l") == ctx.tick.script_id)
    file:close()
    assert(os.remove(wake))
end

-- 续启时结果页或脚本中心首页仍在：主控只接收控制消息，不把旧请求交给执行体。
local function restore_blocked()
    state.active_request = {kind = "hunt", request_id = "carry"}
    state.hunt = {phase = "starting", request_id = "carry", hp_floor = 0.4, avoid_damage = true}
    take(10)
    ctx.game.dialog = {dialog_open = true, npc_id = 9900001}
    local report = start({status = "rejected", reason = "dialog_changed", reward_submitted = false})
    assert(report.reason == "window_blocked" and report.last.reward_submitted == false)
    assert(active.kind == "maintenance" and not next(state.sessions))
    ctx.game.dialog = {focused_talk_dialog_open = true}
    assert(manager.step(ctx, state) and active.kind == "maintenance" and not next(state.sessions))
    ctx.game.dialog, ctx.game.shop = nil, {open = true}
    assert(manager.step(ctx, state) and active.kind == "maintenance" and not next(state.sessions))
end

assert(start().reward == "daily")
now = now + 3
ctx.game.dialog = {dialog_open = true}
assert(manager.step(ctx, state) and not next(stops) and ctx.state.rewards_report.reason == "window_blocked")
ctx.game.dialog, ctx.game.shop = nil, {open = true}
assert(manager.step(ctx, state) and not next(stops))
ctx.game.shop, actor.hp = nil, 0
assert(manager.step(ctx, state) and not next(stops))
actor.hp = 100
assert(manager.step(ctx, state) and not state.condition.dead and not next(stops)) -- 同角色实际恢复后方可交接。
state.active_request = {kind = "hunt", request_id = "carry"}
state.hunt = {phase = "starting", request_id = "carry", hp_floor = 0.4, avoid_damage = true}
take()
local report = start({status = "claimed"})
assert(active.request_id == "carry" and state.hunt.hp_floor == 0.4 and not next(state.pending_moves))
assert(report.daily == "claimed" and report.tier == 10)
now = now + 2
take(10)
report = start({status = "rejected", reason = "insufficient_time", online_minutes = 7, claimed_tiers = {}})
assert(report.next_at == now + 180 and report.online_minutes == 7)
now = now + 120
assert(start().next_at == now + 60 and active.kind == "idle") -- 重启保留领取进度，但不重放目标。
now = now + 59
assert(manager.step(ctx, state) and not next(stops))
now = now + 1
take(10)
-- 账号已在别处领过 30 分钟档，且当前已满足 60 分钟，不从本次登录重新计时。
report = start({status = "claimed", online_minutes = 79, claimed_tiers = {10, 30}})
assert(report.tier == 60 and report.online["30"] == "already_claimed" and report.online["10"] == "claimed")
now = now + 2
take(60)
report = start({status = "unknown", reason = "reward_close_unconfirmed", close_attempts = 3,
    close_error = "reward_close_unconfirmed"})
assert(report.online["60"] == "unknown" and report.tier == 120)
assert(report.last.close_attempts == 3 and report.last.close_error == "reward_close_unconfirmed")
now = report.next_at
take(120)
report = start() -- 宿主在提交后中断，没有回执也不能重新请求该档。
assert(report.online["60"] == "unknown" and report.online["120"] == "unknown" and report.tier == 240)
now = report.next_at
take(240)
report = start({status = "rejected", reason = "inventory_full", online_minutes = 260, claimed_tiers = {10, 30}})
assert(report.tier == 240 and report.next_at == now + 300)
now = report.next_at
take(240)
report = start({status = "unknown", reason = "script_center_not_confirmed", reward_submitted = false})
assert(report.tier == 240 and report.next_at == now + 300)
now = report.next_at
take(240)
report = start({status = "claimed", online_minutes = 500, claimed_tiers = {10, 30, 240}})
assert(report.tier == 360)
now = now + 2
take(360)
assert(start({status = "already_claimed", online_minutes = 500, claimed_tiers = {10, 30, 240, 360}}).tier == 480)
now = now + 2
take(480)
assert(start({status = "claimed", online_minutes = 500, claimed_tiers = {10, 30, 240, 360, 480}}).status == "finished")
now = midnight + 86399
assert(manager.step(ctx, state) and not next(stops))
now = now + 1
state.active_request = {kind = "navigate", request_id = "old"}
take()
ctx.game.world.scene_generation = 5
report = start({status = "claimed"})
assert(active.kind == "idle" and report.daily == "unknown" and report.tier == 10 and not report.online["10"])
now = now + 2
take(10)
report = start({status = "already_claimed", online_minutes = 20, claimed_tiers = {10}})
assert(report.tier == 30 and report.next_at == now + 600)
now = midnight + 2 * 86400
take()
report = start({status = "rejected", reason = "inventory_full"})
assert(report.tier == 10)
now = now + 2
take(10)
report = start({status = "rejected", reason = "insufficient_time", online_minutes = 0, claimed_tiers = {}})
assert(report.reward == "daily" and report.next_at == now + 298)
-- 正在交接时跨日，未决签到可能已经登记在新的一天，不能跨日重放。
now = midnight + 3 * 86400 - 1
take()
now = now + 2
report = start({status = "unknown", reason = "receipt_changed"})
assert(report.daily == "unknown" and report.tier == 10 and not report.online_minutes)
now = now + 2
take(10)
report = start({status = "rejected", reason = "insufficient_time", online_minutes = 3, claimed_tiers = {}})
assert(report.next_at == now + 420)
now = report.next_at
restore_blocked()
ctx.game.shop = nil
assert(manager.step(ctx, state) and active.request_id == "carry" and next(state.sessions))
now = now + 301
restore_blocked()
local function send(id, kind, fields)
    local f = assert(io.open(root .. "/queue/slot1.cmd", "w"))
    f:write("id=", id, "\nkind=", kind, "\nttl=0\nsource=host\n", fields or "")
    f:close()
end
send("while-blocked", "hunt")
assert(manager.step(ctx, state) and active.kind == "maintenance" and not next(state.sessions))
assert(state.pending_command.id == "while-blocked" and not state.active_request)
assert(not io.open(root .. "/queue/done/while-blocked") and not io.open(root .. "/queue/rejected/while-blocked"))
send("stop-blocked", "stop")
assert(manager.step(ctx, state) and active.kind == "maintenance" and not state.active_request)
local denied = assert(io.open(root .. "/queue/rejected/while-blocked"))
assert(denied:read("l") == "rejected=superseded")
denied:close()
assert(os.remove(root .. "/queue/rejected/while-blocked"))
assert(os.remove(root .. "/queue/done/stop-blocked"))
ctx.game.shop = nil
assert(manager.step(ctx, state) and active.kind == "idle" and not state.pending_command)
now = now + 301
restore_blocked()
ctx.game.world.scene_generation, ctx.game.shop = 6, nil
assert(manager.step(ctx, state) and active.kind == "idle" and state.hunt.reason == "reward_scene_changed")
now = now + 301
state.active_request = {kind="hunt", request_id="stopped-before-claim"}
take(10)
report = start({status="rejected", reason="cancelled", reward_submitted=false})
assert(active.kind == "idle" and not state.active_request and report.last.reason == "cancelled")
-- 旧命令可能已经换过内部请求号，CLI 和 Web 一直等的是最初的命令号。
for _, kind in ipairs({"navigate", "combat"}) do
    now = now + 301
    local command = "original-" .. kind
    state.active_request = {kind = kind, request_id = "internal-" .. kind, command_id = command}
    take(10)
    if kind == "combat" then ctx.game.dialog = {dialog_open = true, npc_id = 9900001} end
    start({status = "rejected", reason = "cancelled", reward_submitted = false})
    assert(not state.active_request and not next(state.pending_moves))
    local name = root .. "/queue/move-results/" .. command
    local result = assert(io.open(name))
    assert(result:read("l") == "rejected=cancelled")
    result:close()
    assert(os.remove(name))
    ctx.game.dialog = nil
    assert(manager.step(ctx, state) and active.kind == "idle" and not io.open(name))
end
-- 放键过程中撤回授权，不派发奖励；原目标在交接空档被禁用也不能恢复。
now = now + 301
state.active_request = {kind="hunt", request_id="revoked"}
state.hunt = {phase="starting", request_id="revoked"}
take(10)
configure("manage_hunt=0\n")
start({status="rejected", reason="dialog_changed", reward_submitted=false})
assert(active.kind == "idle" and not state.active_request and state.hunt.reason == "hunt_disabled")
now = now + 301
assert(manager.step(ctx, state) and next(stops))
configure("manage_rewards=0\n")
released = true
assert(manager.step(ctx, state) and ctx.state.rewards_report.status == "disabled")
assert(not io.open(wake) and not receipt.load(path))
configure("resident_rewards_enabled=0\n")
assert(start().status == "disabled")
now = now + 3600
assert(manager.step(ctx, state) and not next(stops))
-- 故障续启：结算原收据，残窗期间也要启动受管会话。窗口清空后只执行新指令。
configure("")
start()
now = now + 301
state.active_request = {kind = "navigate", request_id = "old-leg", command_id = "old-move"}
take(10)
local children, facts = {}, {}
ctx.plugins.start = function(id, source)
    children[id] = assert(load(source, "@" .. id, "t", setmetatable({}, {__index = _G})))()
    return id
end
ctx.events.poll = function() return {events = {}} end
ctx.shared.read = function(topic) return facts[topic] end
ctx.shared.publish = function(topic, value)
    if topic == "agent.goal.request" then active = value end
    facts[topic] = {value = value, session_id = ctx.tick.script_id}
    return true
end
local points = assert(io.open(root .. "/targets.conf", "w"))
points:write("104000000:point:next=123,50\n")
points:close()
ctx.agent_maintenance, actor.job = true, 111 -- 已达转职门槛，不能再自动交出控制权。
for _, service in ipairs({"reward", "teleport"}) do
    ctx.handoff_idle, ctx.game.dialog = service, {focused_talk_dialog_open = true}
    ctx.tick.time, facts = ctx.tick.time + 1, {}
    report = start(service == "reward" and {status = "unknown", reason = "reward_close_unconfirmed"} or nil)
    assert(report.reason == "window_blocked" and report.handoff_idle == service)
    assert(active.kind == "maintenance" and not state.active_request and not state.maintenance.job)
    local workers = facts["agent.workers"].value
    assert(children[workers.scheduler] and children[workers.movement] and children[workers.combat])
    local scheduler = children[workers.scheduler]
    local child = {state = {bot_root = root}, game = ctx.game, shared = ctx.shared, events = ctx.events,
        tick = {time = ctx.tick.time, script_id = workers.scheduler, session_status = ctx.tick.session_status}}
    assert(scheduler.main(child) == true and not child.state.agent_goal_id)
    if service == "reward" then
        local result = assert(io.open(root .. "/queue/move-results/old-move"))
        assert(result:read("l") == "rejected=cancelled")
        result:close()
        assert(os.remove(root .. "/queue/move-results/old-move"))
        assert(receipt.load(ledger).online["10"] == "unknown" and not receipt.load(path))
    end
    ctx.game.dialog, now = nil, now + 3600
    ctx.tick.time = ctx.tick.time + 1
    assert(manager.step(ctx, state) == true and active.kind == "idle" and not next(stops))
    assert(ctx.state.rewards_report.reason == "handoff_idle" and not state.maintenance.job)
    local snapshot = assert(io.open(root .. "/state.json"))
    assert(snapshot:read("a"):find('"handoff_idle":"' .. service .. '"', 1, true))
    snapshot:close()
    -- 迟到的窗口可能出现在主控提交药品后的下一拍。立即撤下输入，关窗后再核对结果。
    local withdrawn = false
    ctx.game.player = {use_item = function(item) withdrawn = item == nil end}
    state.condition.pending = {kind = "item", resource = "hp", id = 2000000, held = true, sent = ctx.tick.time}
    ctx.game.shop = {open = true}
    assert(manager.step(ctx, state) == true and active.kind == "maintenance" and withdrawn)
    ctx.game.shop, ctx.game.player = nil, nil
    ctx.tick.time = ctx.tick.time + 3
    local old = "stale-" .. service
    send(old, "move", "session_id=old\ncharacter_id=12\nmove_kind=point\ntarget=next\n")
    assert(manager.step(ctx, state) == true and not state.active_request)
    local rejected = assert(io.open(root .. "/queue/rejected/" .. old))
    assert(rejected:read("a"):find("session_changed", 1, true))
    rejected:close()
    assert(os.remove(root .. "/queue/rejected/" .. old))
    ctx.tick.time = ctx.tick.time + 1
    local id = "after-" .. service
    ctx.handoff_from = service == "reward" and "predecessor" or nil
    send(id, "move", "session_id=" .. (ctx.handoff_from or ctx.tick.script_id) .. "\ncharacter_id=12\n"
        .. "map_id=104000000\nscene_generation=6\nmove_kind=point\ntarget=next\n")
    assert(manager.step(ctx, state) == true and active.request_id == id)
    ctx.handoff_from = nil
    child.tick.time = ctx.tick.time
    assert(scheduler.main(child) == true and facts["agent.goal.status"].value.state == "active")
    assert(facts["agent.goal.status"].value.request_id == id and not next(stops))
    assert(os.remove(root .. "/queue/done/" .. id))
end
assert(os.remove(root .. "/targets.conf"))
ctx.agent_maintenance, ctx.handoff_idle, actor.job = nil, nil, 112
configure("resident_rewards_enabled=0\n")
-- 显式限时运行和交接续启共用此入口。运行时不会把主控的时限传给插件。
local children = 0
ctx.bot_deadline_ms = now * 1000 + 20000
ctx.plugins.start = function(id, source, package_root)
    assert(package_root == "bot")
    local env = setmetatable({}, {__index = _G})
    local entry = assert(load(source, "@" .. id, "t", env))()
    local child = entry.context
    child.tick = {session_status = function(parent)
        assert(parent == ctx.tick.script_id)
        return {status = "cancelled", reason = "time_limit"}
    end}
    local result, reason = entry.main(child)
    assert(result == "done" and reason == "manager_ended")
    children = children + 1
    return id
end
start()
assert(children == 3)
-- 如果窗口比续启晚出现，移动和战斗仍各自撤下输入，避免制造无进展重规划。
for _, name in ipairs({"movement", "combat"}) do
    local entry = setmetatable({}, {__index = _G})
    assert(loadfile("bot/agent_" .. name .. ".lua", "t", entry))()
    local stopped = false
    local game = {dialog={dialog_open=true, npc_id=9900001}, player={stop=function(scope) stopped=scope end}}
    assert(entry.main({game=game, state={}, tick=ctx.tick, shared=ctx.shared, events=ctx.events}))
    assert(stopped == "owned")
end
os.time = clock
assert(os.remove(ledger))
assert(os.remove(root .. "/config.conf"))
print("reward handoff tests passed")
