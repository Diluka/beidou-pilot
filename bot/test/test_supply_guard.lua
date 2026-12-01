package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local io_module, supply, travel, sustain = require("lib.io"), require("lib.supply"), require("lib.travel"), require("lib.sustain")
local old_open, old_poll, old_publish, old_event = io.open, io_module.poll, io_module.publish, io_module.event
local old_check, old_load, old_new, old_step, old_sustain = supply.check, travel.load_route, travel.new, travel.step, sustain.step
local events, stops, check_result, checks, sustains = {}, 0, nil, 0, 0
local plan = "hunt_map=2\nsafe_map=1\n"
io.open = function(path, mode)
    if path == "/guard/plan.conf" then return {read=function() return plan end, close=function() end} end
    -- The precheck decision file stays absent here, so the wait runs into the 30s local fallback.
    return old_open(path, mode)
end
io_module.poll = function() return {} end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events+1] = {kind=kind,data=data}; return true end
supply.check = function(_, inventory)
    checks = checks + 1
    if inventory == nil then return {status="error",reason="inventory_unavailable"} end
    return check_result
end
sustain.step = function() sustains = sustains + 1; return false end
travel.load_route = function(path)
    if path:match("retreat") then return {{map=2,portal="out00",x=50,y=100}}, 1 end
    return {{map=1}}, 2
end
travel.new = function(legs, goal) return {legs=legs,goal=goal} end
travel.step = function() return "running" end
local ctx = {tick={time=0,script_id="guard"}, state={bot_root="/guard",bot={mode="idle",config={}}},
    scene={terrain={status="available", navigation=dofile("bot/test/fixtures/synthetic.lua").navigation}},
    game={character={x=50,y=100,on_ground=true,hp=100,max_hp=100,mp=100,max_mp=100},
        world={ready=true,map_id=1,scene_generation=1}, scene={}, inventory={status="ok",items={}},
        player={status=function() return {slots={item={}},held={}} end,
            stop=function() stops=stops+1 end, move=function() end, skill=function() end}}}
ctx.state.bot.player=ctx.game.player
local file=assert(old_open("bot/main.lua")); local tick=assert(load(file:read("*a") .. "\nreturn main"))(); file:close()
local function last(kind)
    for i=#events,1,-1 do if events[i].kind==kind then return events[i].data end end
end
local function has(kind)
    for _, event in ipairs(events) do if event.kind == kind then return event.data end end
end

-- Low supply on a safe map only blocks traveling to the bound hunt map; it must never retire.
check_result={status="low",reason="low",items={{kind="red",item_id=2000000,quantity=2,threshold=5}}}
tick(ctx)
assert(not ctx.state.travel and stops > 0 and ctx.state.bot.mode == "idle")
assert(last("supply/low") and not has("supply/precheck") and not ctx.state.supply_precheck)
local rate_limited = #events
ctx.tick.time=1; tick(ctx); assert(#events == rate_limited, "events must be rate limited")
ctx.tick.time=11; tick(ctx); assert(#events == rate_limited+2)
check_result={status="error",reason="invalid_config"}; ctx.tick.time=12; tick(ctx)
assert(last("supply/error") and last("supply/error").reason == "invalid_config" and not ctx.state.travel)
ctx.game.inventory.status="unavailable"; ctx.tick.time=13; tick(ctx)
assert(last("supply/error").reason == "inventory_unavailable" and not ctx.state.travel)
ctx.game.inventory.status="ok"; check_result={status="full",reason="full"}; ctx.tick.time=14; tick(ctx)
assert(ctx.state.travel, "restored supplies must start travel on next tick")
ctx.state.travel=nil; check_result={status="not_configured",reason="not_configured"}; ctx.tick.time=15; tick(ctx)
assert(ctx.state.travel, "no supply config remains compatible")
ctx.state.travel=nil

-- Low supply on the bound hunt map opens a host precheck and holds the input for one decision
-- window; only the fully validated local fallback may start the configured retreat.
ctx.state.bot.mode = "recover"
ctx.state.supply_guard_at, ctx.state.supply_guard_reason = nil, nil
ctx.game.world.map_id, ctx.game.world.scene_generation = 2, 2
ctx.tick.time, check_result, events = 20, {status="low",reason="low",items={{kind="red",item_id=2000000,quantity=1,threshold=5}}}, {}
assert(tick(ctx) == nil, "a low-supply hunting bot must keep the main loop while waiting")
local precheck = ctx.state.supply_precheck
assert(precheck and precheck.source == "map_binding" and precheck.request_id
    and precheck.request_id:match("^auto%-guard%-%d+$"),
    "dangerous-map low supply must wait for the host precheck instead of retreating")
assert(ctx.state.bot.mode == "idle" and not ctx.state.supply_retreat and not ctx.state.travel,
    "the trigger tick must not begin a retreat")
local low = last("supply/low")
assert(low and low.request_id == precheck.request_id and low.map_id == 2 and low.goal == 2
    and low.safe_map == 1 and low.travel_blocked == "supply_low",
    "the precheck request must carry the confirmed low-supply facts and its request id")
local wait = last("travel/wait")
assert(wait and wait.reason == "supply_low" and wait.goal == 2 and wait.safe_map == 1 and wait.retreat == true)
ctx.tick.time = 21; local held = #events
assert(tick(ctx) == nil and #events == held and ctx.state.supply_precheck == precheck)
ctx.tick.time = 50
assert(tick(ctx) == nil)
local fallback = last("supply/precheck")
assert(fallback and fallback.result == "fallback" and fallback.request_id == precheck.request_id,
    "an unanswered precheck must publish the validated local fallback")
local retreat = last("supply/retreat")
assert(retreat and retreat.result == "started" and retreat.request_id == precheck.request_id
    and retreat.goal == 1 and ctx.state.bot.mode == "retreat" and ctx.state.supply_retreat
    and ctx.state.supply_retreat.source == "map_binding" and ctx.state.travel,
    "the validated local fallback must start the configured retreat")
ctx.tick.time = 51
assert(tick(ctx) == nil and ctx.state.supply_retreat.status == "withdrawing",
    "running retreat must retain the main loop")

-- A safe_map-only plan uses the same precheck handshake and local fallback.
plan = "safe_map=1\nretreat_route=/guard/route.retreat.json\n"
ctx.state.travel, ctx.state.supply_retreat = nil, nil
ctx.state.bot.mode = "recover"
ctx.game.world.scene_generation = 3
ctx.tick.time, check_result, events = 60, {status="low",reason="low",items={{kind="red",item_id=2000000,quantity=1,threshold=5}}}, {}
assert(tick(ctx) == nil and ctx.state.supply_precheck and ctx.state.bot.mode == "idle")
low, wait, retreat = last("supply/low"), last("travel/wait"), nil
assert(low and low.request_id and low.goal == nil and low.safe_map == 1,
    "safe_map-only plans must still publish the confirmed low-supply facts")
assert(wait and wait.reason == "supply_low" and wait.goal == nil
    and wait.safe_map == 1 and wait.retreat == true)
ctx.tick.time = 90
assert(tick(ctx) == nil)
local fallback_safe_map = last("supply/precheck")
assert(fallback_safe_map and fallback_safe_map.result == "fallback"
    and last("supply/retreat").result == "started"
    and last("supply/retreat").goal == 1 and ctx.state.bot.mode == "retreat" and ctx.state.travel,
    "safe_map-only plans must hand dangerous-map low supply to the validated retreat")

-- Predictable supply failures must block without fabricating a retreat and without protection.
ctx.state.travel, ctx.state.supply_retreat = nil, nil
ctx.state.bot.mode = "recover"
ctx.game.world.scene_generation = 4
ctx.tick.time, check_result, events = 91, {status="error",reason="invalid_config"}, {}
assert(tick(ctx) == nil and not ctx.state.travel and not ctx.state.supply_retreat
    and not ctx.state.supply_precheck)
assert(last("supply/error") and last("supply/error").reason == "invalid_config"
    and ctx.state.bot.mode ~= "supply_hold",
    "safe_map-only invalid config must block without fabricating a retreat")
ctx.game.inventory.status, ctx.tick.time, check_result, events = "unavailable", 92, nil, {}
assert(tick(ctx) == nil and not ctx.state.travel and not ctx.state.supply_retreat
    and not ctx.state.supply_precheck)
assert(last("supply/error") and last("supply/error").reason == "inventory_unavailable"
    and ctx.state.bot.mode ~= "supply_hold",
    "safe_map-only unknown inventory must block without fabricating a retreat")
io.open, io_module.poll, io_module.publish, io_module.event = old_open, old_poll, old_publish, old_event
supply.check, travel.load_route, travel.new, travel.step, sustain.step = old_check, old_load, old_new, old_step, old_sustain
print("travel supply guard tests passed")
