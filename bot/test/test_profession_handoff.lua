local manager = require("lib.agent.manager")
local root = "tmp/bot-profession-test"
local wake = root .. "/advance.request"
local receipt = root .. "/growth-advance.receipt.lua"
local actor = {id = 21, job = 100, hp = 50, level = 29, ap = 0, sp = 0}
local session = string.rep("c", 32)
local starts, stops, released, requests = {}, {}, false, {}
local ctx = {
    state = {bot_root = root}, plugin_root = "bot", plugin_package_root = "bot",
    scene = {terrain = {status = "available", monster_spawns = {}}},
    game = {character = actor, world = {ready = true, map_id = 104000000, scene_generation = 4},
        scene = {monsters_complete = true, monsters = {}}},
    tick = {time = 1, script_id = session, session_status = function(id)
        return {status = stops[id] and "cancelled" or "running", control_released = released}
    end},
    plugins = {
        start = function(id) assert(not starts[id]); starts[id] = true; return id end,
        stop = function(id) assert(starts[id] and not stops[id]); stops[id] = true; return true end,
    },
    events = {publish = function() end},
    shared = {read = function() end, publish = function(topic, value) requests[topic] = value; return true end},
}
local state = manager.new()
local ok, reason = manager.step(ctx, state)
assert(not ok and reason == "target_job_required" and not next(starts))
local function configure(settings)
    local file = assert(io.open(root .. "/config.conf", "w"))
    file:write(settings)
    file:close()
end
local ap_only = "manage_sp=0\nmanage_advance=0\n"
configure(ap_only .. "manage_ap=1\n")
assert(manager.step(ctx, state) and next(starts))
state.active_request = {kind = "hunt", request_id = "hunt"}
state.hunt = {phase = "starting", request_id = "hunt", hp_floor = 0.3, avoid_damage = true}
-- 升级加点只短暂停手，不能每级重建三个执行体或让未放键时的请求进入原生事务槽。
local points = 0
ctx.game.player = {stop = function() end, auto_ap = function() points = points + 1; return true end}
actor.strength, actor.dexterity, actor.intelligence, actor.luck, actor.ap = 12, 5, 4, 4, 5
assert(manager.step(ctx, state) and requests["agent.profession.allocating"] == true)
assert(manager.step(ctx, state) and points == 0 and not next(stops))
released = true
assert(manager.step(ctx, state) and points == 1)
configure(ap_only .. "manage_ap=0\n")
assert(manager.step(ctx, state) and ctx.state.profession_report.reason == "ap_confirmation_pending")
actor.ap, actor.strength = 0, 17
assert(manager.step(ctx, state) and manager.step(ctx, state))
assert(requests["agent.profession.allocating"] == false and not next(stops) and points == 1)
assert(not io.open(root .. "/growth-ap.receipt.lua"))
released = false
actor.level = 30
configure("target_job=112\nmanage_advance=0\n")
assert(manager.step(ctx, state) and not next(stops))
configure("target_job=112\nmanage_advance=1\n")
assert(manager.step(ctx, state) and next(stops) and not io.open(wake))
assert(manager.step(ctx, state) and not io.open(wake))
released = true
local action, why = manager.step(ctx, state)
assert(action.done and action.job == 110 and action.before == 100 and why == "advance_handoff")
local marker = assert(io.open(wake))
assert(marker:read("l") == session)
marker:close()
assert(os.remove(wake))
ctx.tick.script_id = string.rep("d", 32)
ctx.advance_resume = {status = "unknown", session = session}
configure(ap_only .. "manage_ap=0\n")
local resumed = manager.new()
assert(manager.step(ctx, resumed) and not io.open(wake))
assert(ctx.state.profession_report.status == "unknown" and requests["agent.goal.request"].request_id == "hunt")
assert(resumed.hunt.request_id == "hunt" and resumed.hunt.hp_floor == 0.3 and not next(resumed.pending_moves))
assert(manager.step(ctx, resumed) and not io.open(wake))
actor.job = 110
assert(manager.step(ctx, resumed) and not io.open(receipt))

-- 明确拒绝后重启仍能与未知结果区分；同级不重发，新等级重新判断。
actor.level = 70
configure("target_job=112\n")
assert(manager.step(ctx, resumed))
local third = manager.step(ctx, resumed)
assert(third.done and third.job == 111)
assert(os.remove(wake))
local refusal = assert(io.open(root .. "/advance.rejected", "w"))
refusal:write("session=", ctx.tick.script_id, "\n")
refusal:close()
ctx.advance_resume, ctx.tick.script_id = nil, string.rep("e", 32)
local restarted = manager.new()
assert(manager.step(ctx, restarted) and ctx.state.profession_report.status == "rejected")
assert(not io.open(wake))
actor.level = 71
assert(manager.step(ctx, restarted))
assert(manager.step(ctx, restarted).job == 111)
assert(os.remove(root .. "/advance.rejected"))
assert(os.remove(wake))
assert(os.remove(receipt))
assert(os.remove(root .. "/config.conf"))

-- 调度先于两个执行体恢复，旧心跳已过期。三秒以上的加点暂停不算失联时间。
local scheduler = setmetatable({}, {__index = _G})
assert(loadfile("bot/agent_scheduler.lua", "t", scheduler))()
local paused, last, cancel = false, nil, nil
local runtime = {
    state = {bot_root = root}, tick = {time = 0, script_id = "test"},
    shared = {
        read = function(topic)
            if topic == "agent.goal.request" then
                return {value = {request_id = "r", kind = "navigate", target_kind = "point", x = 1, y = 2}}
            end
            if topic == "agent.profession.allocating" then return {value = paused} end
            if topic == "agent.goal.cancel" then return cancel end
        end,
        publish = function(topic, value)
            if topic == "agent.goal.status" then last = value end
            return true
        end,
    },
    events = {poll = function() return {} end, publish = function() return true end},
}
assert(scheduler.main(runtime) and last.state == "active")
paused, runtime.tick.time = true, 0.1
assert(scheduler.main(runtime))
paused, runtime.tick.time = false, 4
assert(scheduler.main(runtime) and last.state == "active", last.reason)
runtime.tick.time = 8
assert(scheduler.main(runtime) and last.reason == "executor_missing")
runtime.state, runtime.tick.time = {bot_root = root}, 10
assert(scheduler.main(runtime) and last.state == "active")
paused, cancel = true, {value = {request_id = "r"}}
assert(scheduler.main(runtime))
paused, cancel, runtime.tick.time = false, nil, 15
assert(scheduler.main(runtime) and last.state == "cancelled")
print("profession handoff tests passed")
