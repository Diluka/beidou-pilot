package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local io_module, supply, idle = require("lib.io"), require("lib.supply"), require("lib.idle")
local sustain, travel = require("lib.sustain"), require("lib.travel")
local old_sustain, old_idle, old_open, old_load, old_step = sustain.step, idle.step, io.open, travel.load_route, travel.step
local old_poll, old_publish, old_event, old_check = io_module.poll, io_module.publish, io_module.event, supply.check
local plan, route, result, reason, heals, advances, refuge_calls = "", nil, "running", nil, 0, 0, 0
local events, stops, commands, decisions, potion, full = {}, 0, {}, {}, false, false
io.open = function(path, mode)
    if path == "/test/plan.conf" then return {read=function() return plan end, close=function() end} end
    local request_id = path:match("^/test/supply/decision%.([%w_%-]+)$")
    if request_id then
        local content = decisions[request_id]
        if not content then return nil end
        decisions[request_id] = nil
        return {read=function() return content end, close=function() end}
    end
    return old_open(path, mode)
end
sustain.step = function()
    heals = heals + 1
    if potion then return true, "hp_potion", true end
    return false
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
supply.check = function(_, inventory)
    if not inventory then return {status="error", reason="inventory_unavailable"} end
    return full and {status="full", reason="full"}
        or {status="low", reason="low", items={{kind="arrow", quantity=3}}}
end
local function start(mode, terrain_available)
    local player = {status=function() return {busy=false, blocked_reason=nil, held={},
            slots={item={}, transaction={}}} end,
        stop=function() stops=stops+1; return true end, move=function() end, skill=function() end,
        jump=function(held) assert(held==false) end, pickup=function(held) assert(held==false) end,
        use_item=function() end}
    local terrain = terrain_available == false and {status="unavailable"}
        or {status="available", navigation=dofile("bot/test/fixtures/synthetic.lua").navigation}
    return {tick={time=0,script_id="session-1"}, state={bot_root="/test",bot={mode=mode,config={},player=player}},
        scene={terrain=terrain},
        game={character={id=7,x=50,y=100,on_ground=true,hp=10,max_hp=10,mp=10,max_mp=10},
            world={ready=true,map_id=1,scene_generation=1},scene={},inventory={status="ok",items={}},player=player}}
end
local function last(kind)
    for i=#events,1,-1 do if events[i].kind==kind then return events[i].data end end
end
local file=assert(old_open("bot/main.lua")); local tick=assert(load(file:read("*a") .. "\nreturn main"))(); file:close()

-- An automatic hunt low water opens the precheck; a decision that cannot be backed by a fully
-- validated local plan is treated as a rejection and the hunt continues.
local ctx=start("hunt", false)
assert(tick(ctx)==nil and stops>0 and heals==1 and advances==0)
local low=last("supply/low")
assert(low and low.session_id=="session-1" and low.request_id and not last("supply/retreat"))
assert(ctx.state.bot.mode=="hunt" and ctx.state.supply_precheck and not ctx.state.supply_retreat)
decisions[ctx.state.supply_precheck.request_id] = "ok"
ctx.tick.time=1; assert(tick(ctx)==nil)
assert(last("supply/error") and last("supply/error").reason=="safe_map_unavailable",
    "an approved decision without a validated retreat plan must report the concrete preflight reason")
assert(ctx.state.bot.mode=="hunt" and not ctx.state.supply_retreat and advances==0,
    "a failed preflight must keep hunting and never start a retreat")
local lows_after_reject = 0
for _, event in ipairs(events) do if event.kind == "supply/low" then lows_after_reject = lows_after_reject + 1 end end
ctx.tick.time=2; tick(ctx)
assert(lows_after_reject == (function() local count = 0
    for _, event in ipairs(events) do if event.kind == "supply/low" then count = count + 1 end end
    return count end)(), "an automatic preflight rejection must back off before requesting again")
ctx.tick.time=61; tick(ctx)

-- An approved explicit command starts the retreat from the saved middle leg.
plan="safe_map=2\n"
route={{map=9,portal="first",x=50,y=100},{map=1,portal="second",x=50,y=100}}
ctx=start("follow")
commands={{id="supply-1",kind="supply",_ok=true}}
assert(tick(ctx)==nil and advances==0 and ctx.state.bot.mode=="follow" and ctx.state.supply_precheck)
assert(last("supply/low").request_id=="supply-1")
decisions["supply-1"]="ok"
ctx.tick.time=1
assert(tick(ctx)==nil and advances==1 and ctx.state.bot.mode=="retreat" and ctx.state.bot.target==nil)
assert(last("supply/command").result=="retreat" and last("supply/command").request_id=="supply-1")
assert(last("supply/retreat").result=="started" and last("supply/retreat").leg==2
    and last("supply/retreat").request_id=="supply-1")
ctx.tick.time=2; ctx.game.world.ready=false
assert(tick(ctx)==nil and advances==1 and ctx.state.supply_retreat.status=="waiting_observation")
ctx.tick.time=3; ctx.game.world.ready=true; potion=true; result,reason="failed","blocked"
assert(tick(ctx)==nil and advances==2)
assert(last("supply/retreat").result=="failed" and last("supply/retreat").reason=="blocked")
assert(ctx.state.bot.mode=="supply_hold" and ctx.state.bot.last_error=="supply_retreat_blocked")
assert(ctx.state.supply_retreat.status=="sheltered",
    "local shelter is not arrival at the configured safe map")
potion=false
ctx.tick.time=4; commands={{id="follow-again",kind="follow",target="owner",_ok=true}}
assert(tick(ctx)==nil and last("command/follow").reason=="supply_protected" and ctx.state.bot.mode=="supply_hold")
local shelter_ticks=refuge_calls
ctx.tick.time=5; commands={{id="stop",kind="stop",_ok=true}}
assert(tick(ctx)==nil and refuge_calls==shelter_ticks and ctx.state.supply_retreat.status=="stopped")
ctx.tick.time=6; ctx.game.world.map_id=2
assert(tick(ctx)==nil and last("supply/retreat").result=="failed", "stop cannot become successful arrival")

-- A route that cannot be validated locally rejects an approved decision before takeover.
ctx=start("follow"); result,reason="running",nil; route[2].map=3
commands={{id="off-route",kind="supply",_ok=true}}
assert(tick(ctx)==nil and ctx.state.supply_precheck and advances==2)
decisions[ctx.state.supply_precheck.request_id]="ok"
ctx.tick.time=1
assert(tick(ctx)==nil and last("supply/command").result=="error"
    and last("supply/command").reason=="current_map_unavailable" and advances==2)
assert(ctx.state.bot.mode=="follow" and not ctx.state.supply_retreat,
    "an approved decision with an unvalidated route must not start a retreat")
route[2].map=1

-- Retreat start without a traversable observation frame stays pending and then fails.
ctx=start("follow"); ctx.game.character.x=nil
commands={{id="missing-observation",kind="supply",_ok=true}}
assert(tick(ctx)==nil and ctx.state.supply_precheck and advances==2)
decisions[ctx.state.supply_precheck.request_id]="ok"
ctx.tick.time=1
assert(tick(ctx)==nil and ctx.state.supply_retreat.status=="waiting_observation" and advances==2)
ctx.tick.time=11
assert(tick(ctx)==nil and last("supply/retreat").reason=="world_unavailable" and advances==2)

-- A stop before the precheck resolves cancels the transaction without a retreat.
ctx=start("follow")
commands={{id="stopped-before-start",kind="supply",_ok=true},{id="early-stop",kind="stop",_ok=true}}
assert(tick(ctx)==nil and last("supply/command").reason=="operator_stopped" and advances==2)
assert(ctx.state.supply_retreat.status=="stopped" and not ctx.state.supply_precheck)

-- Arrival still finishes the summon-style retreat session.
ctx=start("follow"); commands={{id="arrival",kind="supply",_ok=true}}
assert(tick(ctx)==nil and ctx.state.supply_precheck and advances==2)
decisions[ctx.state.supply_precheck.request_id]="ok"
ctx.tick.time=1; assert(tick(ctx)==nil and advances==3)
ctx.tick.time=2; ctx.game.world.map_id=2; ctx.game.world.scene_generation=2
assert(tick(ctx)==nil and last("supply/retreat").result=="started", "map id alone cannot complete active travel")
ctx.tick.time=3; result="done"
assert(tick(ctx)=="done" and last("supply/retreat").result=="arrived" and ctx.state.supply_retreat.status=="arrived")
assert(last("supply/retreat").character_id==7, "arrival must identify the character that retreated")

sustain.step, idle.step, io.open, travel.load_route, travel.step = old_sustain, old_idle, old_open, old_load, old_step
io_module.poll, io_module.publish, io_module.event, supply.check = old_poll, old_publish, old_event, old_check
print("supply stop tests passed")
