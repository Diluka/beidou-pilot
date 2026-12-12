local manager = require("lib.agent.manager")
local root = "tmp/bot-profession-test"
local wake = root .. "/advance.request"
local receipt = root .. "/growth-advance.receipt.lua"
local actor = {id = 21, job = 100, hp = 50, level = 29, ap = 0, sp = 0}
local session = string.rep("c", 32)
local starts, stops, released, requests = {}, {}, false, {}
local ctx = {
    state = {bot_root = root}, plugin_root = "bot", plugin_package_root = "bot",
    game = {character = actor, world = {ready = true, map_id = 104000000, scene_generation = 4}},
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
local config = assert(io.open(root .. "/config.conf", "w"))
config:write("target_job=112\n")
config:close()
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
actor.ap, actor.strength = 0, 17
assert(manager.step(ctx, state) and manager.step(ctx, state))
assert(requests["agent.profession.allocating"] == false and not next(stops))
released = false
actor.level = 30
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
local resumed = manager.new()
assert(manager.step(ctx, resumed) and not io.open(wake))
assert(ctx.state.profession_report.status == "unknown" and requests["agent.goal.request"].request_id == "hunt")
assert(resumed.hunt.request_id == "hunt" and resumed.hunt.hp_floor == 0.3 and not next(resumed.pending_moves))
assert(manager.step(ctx, resumed) and not io.open(wake))
actor.job = 110
assert(manager.step(ctx, resumed) and not io.open(receipt))
assert(os.remove(root .. "/config.conf"))
print("profession handoff tests passed")
