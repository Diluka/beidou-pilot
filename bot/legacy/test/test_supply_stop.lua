package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local io_module, supply, idle = require("lib.io"), require("legacy.lib.supply"), require("legacy.lib.idle")
local travel = require("legacy.lib.travel")
local survival_signal = require("legacy.lib.survival_signal")
local hosted = dofile("bot/legacy/test/fixtures/hosted.lua")
local old_idle, old_open, old_load, old_step = idle.step, io.open, travel.load_route, travel.step
local old_signal_publish = survival_signal.publish
local old_poll, old_publish, old_event, old_check = io_module.poll, io_module.publish, io_module.event, supply.current
local plan, route, result, reason, advances, refuge_calls = "", nil, "running", nil, 0, 0
local events, stops, commands, full = {}, 0, {}, false
local signal_result, signal_error, signal_args = true, nil, nil
survival_signal.publish = function(root, session_id, map_id, writer_id)
    signal_args = {root, session_id, map_id, writer_id}
    return signal_result, signal_error
end
io.open = function(path, mode)
    if path == "/test/plan.conf" then return {read=function() return plan end, close=function() end} end
    return old_open(path, mode)
end
travel.load_route = function(_, strict) assert(strict); if route then return route, 2 end end
travel.step = function(state)
    assert(state.retreat and state.index == 2, "start at the saved middle leg, not the first leg")
    advances = advances + 1
    return result, reason
end
idle.step = function(_, _, _, _, options)
    assert(options.refuge_only)
    refuge_calls = refuge_calls + 1
    return "waiting", "safe_platform"
end
io_module.poll = function() local next_commands=commands; commands={}; return next_commands end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events + 1] = {kind=kind,data=data}; return true end
supply.current = function(ctx)
    local inventory = ctx.game.inventory and ctx.game.inventory.status == "ok" and ctx.game.inventory.items or nil
    if not inventory then return {status="error", reason="inventory_unavailable"} end
    return full and {status="full", reason="full"}
        or {status="low", reason="low", items={{kind="arrow", quantity=3}}}
end
local function start(mode, survival_session_id)
    local player = {status=function() return {slots={item={}},held={}} end,
        stop=function() stops=stops+1; return true end, move=function() end, skill=function() end,
        jump=function(held) assert(held==false) end, pickup=function(held) assert(held==false) end,
        use_item=function() end}
    local context = {tick={time=0,script_id="session-1"},
        state={bot_root="/test",bot={mode=mode,config={},player=player}},
        scene={terrain={status="available", navigation=dofile("bot/test/fixtures/synthetic.lua").navigation}},
        game={character={id=7,x=50,y=100,on_ground=true,hp=10,max_hp=10,mp=10,max_mp=10},
            world={ready=true,map_id=1,scene_generation=1},scene={},inventory={status="ok",items={}},player=player}}
    -- R5：会话身份只来自插件主机的 bot.sessions 事实。
    local sessions = {}
    if survival_session_id then sessions.survival = survival_session_id end
    hosted.install(context, {sessions = sessions})
    return context
end
local function last(kind)
    for i=#events,1,-1 do if events[i].kind==kind then return events[i].data end end
end
local file=assert(old_open("bot/legacy/main.lua")); local tick=assert(load(file:read("*a") .. "\nreturn main"))(); file:close()

local ctx=start("hunt")
assert(tick(ctx)==nil and stops>0 and advances==0)
assert(last("supply/low").session_id=="session-1")
assert(last("supply/retreat").reason=="safe_map_unavailable")
assert(mode_of(ctx.state.bot)=="supply_hold" and ctx.state.supply_retreat.status=="sheltered")
assert(ctx.state.supply_retreat.failed=="safe_map_unavailable", "local shelter is not arrival at the configured safe map")
ctx.tick.time=1; tick(ctx); assert(mode_of(ctx.state.bot)=="supply_hold", "failed retreat must stay in safe hold")

plan="safe_map=2\n"
route={{map=9,portal="first",x=50,y=100},{map=1,portal="second",x=50,y=100}}
ctx=start("follow")
commands={{id="supply-1",kind="supply",_ok=true}}
assert(tick(ctx)==nil and advances==1 and mode_of(ctx.state.bot)=="retreat" and ctx.state.bot.target==nil)
assert(last("supply/retreat").leg==2 and last("supply/retreat").request_id=="supply-1")
ctx.tick.time=1; ctx.game.world.ready=false
assert(tick(ctx)==nil and advances==1 and ctx.state.supply_retreat.status=="waiting_observation")
ctx.tick.time=2; ctx.game.world.ready=true; result,reason="failed","blocked"
assert(tick(ctx)==nil and advances==2)
assert(last("supply/retreat").result=="failed" and last("supply/retreat").reason=="blocked")
assert(mode_of(ctx.state.bot)=="supply_hold" and ctx.state.bot.last_error=="supply_retreat_blocked")
ctx.tick.time=3; commands={{id="follow-again",kind="follow",target="owner",_ok=true}}
assert(tick(ctx)==nil and last("command/follow").reason=="supply_protected" and mode_of(ctx.state.bot)=="supply_hold")
local shelter_ticks=refuge_calls
ctx.tick.time=4; commands={{id="stop",kind="stop",_ok=true}}
assert(tick(ctx)==nil and refuge_calls==shelter_ticks and ctx.state.supply_retreat.status=="stopped")
ctx.tick.time=5; ctx.game.world.map_id=2
assert(tick(ctx)==nil and last("supply/retreat").result=="failed", "stop cannot become successful arrival")

ctx=start("follow"); result,reason="running",nil; route[2].map=3
commands={{id="off-route",kind="supply",_ok=true}}
assert(tick(ctx)==nil and last("supply/retreat").reason=="current_map_unavailable" and advances==2)
route[2].map=1
ctx=start("follow"); ctx.game.character.x=nil
commands={{id="missing-observation",kind="supply",_ok=true}}
assert(tick(ctx)==nil and ctx.state.supply_retreat.status=="waiting_observation" and advances==2)
ctx.tick.time=10
assert(tick(ctx)==nil and last("supply/retreat").reason=="world_unavailable" and advances==2)

ctx=start("follow")
commands={{id="stopped-before-start",kind="supply",_ok=true},{id="early-stop",kind="stop",_ok=true}}
assert(tick(ctx)==nil and last("supply/command").reason=="operator_stopped" and advances==2)
assert(ctx.state.supply_retreat.status=="stopped")

ctx=start("follow"); commands={{id="arrival",kind="supply",_ok=true}}
assert(tick(ctx)==nil and advances==3)
ctx.tick.time=1; ctx.game.world.map_id=2; ctx.game.world.scene_generation=2
assert(tick(ctx)==nil and last("supply/retreat").result=="started", "map id alone cannot complete active travel")
ctx.tick.time=2; result="done"
assert(tick(ctx)=="done" and last("supply/retreat").result=="arrived" and ctx.state.supply_retreat.status=="arrived")
assert(last("supply/retreat").character_id==7, "arrival must identify the character that retreated")

-- The dynamic session must notify the exact survival sidecar before reporting
-- supply_handoff. A failed atomic publish keeps both sessions running so the
-- supervisor cannot enter exclusive shop control early.
ctx=start("follow", "survival-session"); result,reason="running",nil
commands={{id="split-arrival",kind="supply",_ok=true}}
assert(tick(ctx)==nil)
ctx.tick.time=1; ctx.game.world.map_id=2; ctx.game.world.scene_generation=2; result="done"
signal_result, signal_error = false, "survival_handoff_publish_failed"
assert(tick(ctx)==nil and ctx.state.supply_retreat.status=="waiting_survival_handoff")
assert(last("supply/retreat").result=="handoff_failed" and ctx.state.bot.supply_inflight=="split-arrival")
assert(signal_args[1]=="/test" and signal_args[2]=="survival-session" and signal_args[3]==2
    and signal_args[4]=="session-1")
signal_result, signal_error = true, nil
ctx.tick.time=2
assert(tick(ctx)=="done" and last("supply/retreat").result=="arrived")
assert(last("supply/retreat").survival_session_id=="survival-session")

supply.current = function() return {status="not_configured", reason="not_configured"} end
plan="safe_map=1\n"; ctx=start("follow")
commands={{id="first",kind="supply",_ok=true}}
assert(tick(ctx)=="done")
assert(last("supply/command").result=="retreat")
local manual=last("supply/retreat")
assert(manual.reason=="manual" and manual.request_id=="first" and manual.session_id=="session-1"
    and manual.character_id==7 and manual.map_id==1 and manual.goal==1)
plan="safe_map=2\n"; ctx=start("follow")
commands={{id="outside",kind="supply",_ok=true}}
assert(tick(ctx)==nil and mode_of(ctx.state.bot)=="follow" and last("supply/command").result=="error")
plan="safe_map=1\nsafe_map=1\n"; ctx=start("follow")
commands={{id="duplicate",kind="supply",_ok=true}}
assert(tick(ctx)==nil and mode_of(ctx.state.bot)=="follow" and last("supply/command").result=="error")
supply.current = function() return {status="full", reason="full"} end
plan="safe_map=1\n"; ctx=start("follow")
commands={{id="full",kind="supply",_ok=true}}
assert(tick(ctx)=="done" and last("supply/retreat").reason=="manual")

ctx=start("follow", "survival-session")
commands={{id="full-split",kind="supply",_ok=true}}
assert(tick(ctx)=="done" and last("supply/retreat").reason=="manual"
    and last("supply/retreat").survival_session_id=="survival-session")
assert(signal_args[2]=="survival-session" and signal_args[3]==1)

ctx=start("idle", "survival-session")
hosted.install(ctx, {sessions={survival="survival-session", idle="idle-session"}})
ctx.state.bot.config = {resident_equipment_enabled=0, resident_ap_enabled=0, resident_sp_enabled=0}
ctx.tick.index, ctx.tick.control_release_pending = 91, true
ctx.tick.session_status = function() return {status="running", control_released=true} end
local supplied_control = {kind="supply", status="waiting_release", controller_session_id="session-1"}
local fact_shared = ctx.shared
ctx.shared = {
    read=function(topic)
        if topic == "bot.sessions" then return fact_shared.read("bot.sessions") end
        if topic == "bot.controller_context" then return {session_id="session-1", value=supplied_control} end
    end,
    publish=function(topic) assert(topic ~= "bot.behavior_retire", "arrival cannot terminate resident sidecars"); return true end,
}
signal_args = nil
commands={{id="scoped-arrival",kind="supply",_ok=true}}
assert(tick(ctx) ~= "done" and ctx.state.supply_retreat.status ~= "arrived", "must cross a released native update")
ctx.tick.time=1; ctx.tick.control_release_pending=false
assert(tick(ctx) ~= "done" and ctx.state.supply_retreat.status ~= "arrived"
    and mode_of(ctx.state.bot) ~= "supply_hold", "a non-ready controller projection cannot complete the handoff")
supplied_control.status, supplied_control.kind = "ready", "hunt"
assert(tick(ctx) ~= "done" and ctx.state.supply_retreat.status ~= "arrived",
    "a non-supply controller projection cannot complete the handoff")
supplied_control.kind, supplied_control.controller_session_id = "supply", "other-session"
assert(tick(ctx) ~= "done" and ctx.state.supply_retreat.status ~= "arrived",
    "another controller session cannot complete the handoff")
supplied_control.controller_session_id = "session-1"
assert(tick(ctx) ~= "done" and ctx.state.supply_retreat.status == "arrived" and mode_of(ctx.state.bot) == "supply_hold")
local arrival = last("supply/retreat")
assert(arrival.handoff_id=="session-1-91" and arrival.handoff_mode=="scoped" and signal_args==nil)
ctx.tick.time=2; commands={{id="another-supply",kind="supply",_ok=true}}
assert(tick(ctx) ~= "done" and last("supply/retreat") == arrival and last("command/supply").reason == "supply_in_flight")
ctx.tick.time=3; commands={{id="resume-known",kind="hunt",_ok=true}}
assert(tick(ctx)==nil and ctx.state.supply_retreat==nil and mode_of(ctx.state.bot)=="hunt")

-- A low stock noticed while idle on a bound hunting map must carry the same
-- handoff as its arrival. The manual command path does not exercise this event.
local scoped = start("idle", "survival-session")
scoped.state.bot.config = ctx.state.bot.config
scoped.shared = ctx.shared
scoped.tick.index, scoped.tick.control_release_pending = 92, false
scoped.tick.session_status = ctx.tick.session_status
plan = "hunt_map=1\nsafe_map=1\n"
supply.current = function()
    return {status="low", reason="low", items={{kind="red", item_id=2000002, quantity=1, threshold=100}}}
end
assert(tick(scoped) ~= "done" and last("supply/low").handoff_id == "session-1-92")
scoped.tick.time = 1
assert(tick(scoped) ~= "done")
local auto = last("supply/retreat")
assert(auto.handoff_id == last("supply/low").handoff_id and auto.automatic and auto.resume_kind == "idle")
scoped.tick.time = 1.5
assert(tick(scoped) ~= "done" and last("supply/retreat") == auto, "same low fact cannot start another transaction")
supply.current = function() return {status="full", reason="full"} end
commands = {{id="automatic-replenished",kind="hunt",_ok=true}}
scoped.tick.time = 2
assert(tick(scoped) ~= "done" and scoped.state.supply_retreat == nil and mode_of(scoped.state.bot) == "idle",
    "confirmed automatic refill restores the old goal instead of forcing a hunt")

idle.step, io.open, travel.load_route, travel.step = old_idle, old_open, old_load, old_step
survival_signal.publish = old_signal_publish
io_module.poll, io_module.publish, io_module.event, supply.current = old_poll, old_publish, old_event, old_check
print("supply stop tests passed")
