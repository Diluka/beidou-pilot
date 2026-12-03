package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local idle = require("lib.idle")
local io_module, supply, travel, sustain = require("lib.io"), require("lib.supply"), require("lib.travel"), require("lib.sustain")
local old_open, old_poll, old_publish, old_event = io.open, io_module.poll, io_module.publish, io_module.event
local old_check, old_load, old_new, old_step, old_sustain = supply.current, travel.load_route, travel.new, travel.step, sustain.step
local old_idle_step = idle.step
local events, stops, check_result, checks, sustains = {}, 0, nil, 0, 0
local idle_calls = 0
local plan = "hunt_map=2\nsafe_map=1\n"
io.open = function(path, mode)
    if path == "/guard/plan.conf" then return {read=function() return plan end, close=function() end} end
    return old_open(path, mode)
end
io_module.poll = function() return {} end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events+1] = {kind=kind,data=data}; return true end
supply.current = function(ctx)
    local inventory = ctx.game.inventory and ctx.game.inventory.status == "ok" and ctx.game.inventory.items or nil
    checks = checks + 1
    if inventory == nil then return {status="error",reason="inventory_unavailable"} end
    return check_result
end
sustain.step = function() sustains = sustains + 1; return false end
idle.step = function() idle_calls = idle_calls + 1; return "waiting", "test" end
travel.load_route = function(path)
    if path:match("retreat") then return {{map=2,portal="out00",x=50,y=100}}, 1 end
    return {{map=1}}, 2
end
travel.new = function(legs, goal) return {legs=legs,goal=goal} end
travel.step = function() return "running" end
local ctx = {tick={time=0,script_id="guard"}, state={bot_root="/guard",bot={ behavior_kind = "idle",config={}}},
    scene={terrain={status="available", navigation=dofile("bot/test/fixtures/synthetic.lua").navigation}},
    game={character={x=50,y=100,on_ground=true,hp=100,max_hp=100,mp=100,max_mp=100},
        world={ready=true,map_id=1,scene_generation=1}, scene={}, inventory={status="ok",items={}},
        player={status=function() return {slots={item={}},held={}} end,
            stop=function() stops=stops+1 end, move=function() end, skill=function() end}}}
ctx.state.bot.player=ctx.game.player
local file=assert(old_open("bot/main.lua")); local tick=assert(load(file:read("*a") .. "\nreturn main"))(); file:close()
check_result={status="low",reason="low",items={{kind="red",item_id=2000000,quantity=2,threshold=5}}}
tick(ctx)
assert(not ctx.state.travel and stops > 0 and mode_of(ctx.state.bot) == "idle")
assert(events[#events-1].kind == "supply/low" and events[#events-1].data.travel_blocked == "supply_low")
assert(events[#events].kind == "travel/wait" and events[#events].data.reason == "supply_low")
local count=#events; ctx.tick.time=1; tick(ctx); assert(#events == count, "events must be rate limited")
ctx.tick.time=11; tick(ctx); assert(#events == count+2)
check_result={status="error",reason="invalid_config"}; ctx.tick.time=12; tick(ctx)
local function saw_supply_error(reason)
    for _, event in ipairs(events) do
        if event.kind == "supply/error" and event.data.reason == reason then return true end
    end
    return false
end
assert(saw_supply_error("invalid_config") and not ctx.state.travel,
    "invalid supply config must block automatic map-bound travel")
ctx.game.inventory.status="unavailable"; ctx.tick.time=13; tick(ctx)
assert(saw_supply_error("inventory_unavailable") and not ctx.state.travel,
    "unknown inventory must block automatic map-bound travel")
ctx.game.inventory.status="ok"; check_result={status="full",reason="full"}; ctx.tick.time=14; tick(ctx)
assert(ctx.state.travel, "restored supplies must start travel on next tick")
ctx.state.travel=nil; check_result={status="not_configured",reason="not_configured"}; ctx.tick.time=15; tick(ctx)
assert(ctx.state.travel, "no supply config remains compatible")

-- #744：补给计划缺失/旧格式不得冻结 idle 自保，也不得伪装成可回图。
plan = "hunt_map=2\nsafe_map=1\n"
ctx.state.travel, ctx.state.supply_retreat = nil, nil
ctx.state.bot.phase, ctx.state.bot.behavior_kind = nil, "idle"
ctx.state.graph, ctx.state.graph_generation, ctx.state.graph_attempt_generation = nil, nil, nil
ctx.game.world.map_id, ctx.game.world.scene_generation = 1, 5
ctx.tick.time, check_result, events = 16, {status="not_configured",reason="supply_plan_required"}, {}
local idle_before = idle_calls
assert(tick(ctx) == nil, "missing supply plan must keep the idle session alive")
assert(idle_calls == idle_before + 1, "missing supply plan must not skip idle self-protection")
assert(not ctx.state.travel and not ctx.state.supply_retreat,
    "missing supply plan must not start travel or retreat")
assert(saw_supply_error("supply_plan_required"), "missing supply plan must still be reported")

ctx.state.travel, ctx.state.supply_retreat = nil, nil
ctx.state.bot.phase = "recover"
ctx.game.world.map_id, ctx.game.world.scene_generation = 2, 2
ctx.tick.time, check_result, events = 20, {status="low",reason="low",items={{kind="red",item_id=2000000,quantity=1,threshold=5}}}, {}
local before_sustain = sustains
assert(tick(ctx) == nil, "revived low-supply bot must not finish on the hunt map")
assert(mode_of(ctx.state.bot) == "retreat" and ctx.state.supply_retreat and ctx.state.supply_retreat.source == "map_binding",
    "recover-to-idle on the hunt map must hand low supply to the retreat state machine")
local low, wait, retreat
for _, event in ipairs(events) do
    if event.kind == "supply/low" then low = event end
    if event.kind == "travel/wait" then wait = event end
    if event.kind == "supply/retreat" then retreat = event end
end
assert(low and low.data.map_id == 2 and low.data.goal == 2)
assert(wait and wait.data.reason == "supply_low" and wait.data.retreat == true)
assert(retreat and retreat.data.result == "started" and ctx.state.travel,
    "dangerous-map low supply must start configured retreat instead of idle guarding")
ctx.tick.time = 21
assert(tick(ctx) == nil and sustains == before_sustain + 2,
    "running retreat must retain the main loop and sustain on every tick")

plan = "safe_map=1\nretreat_route=/guard/route.retreat.json\n"
ctx.state.travel, ctx.state.supply_retreat = nil, nil
ctx.state.bot.phase = "recover"
ctx.game.world.scene_generation = 3
ctx.tick.time, check_result, events = 30, {status="low",reason="low",items={{kind="red",item_id=2000000,quantity=1,threshold=5}}}, {}
assert(tick(ctx) == nil and ctx.state.supply_retreat and ctx.state.supply_retreat.source == "map_binding")
low, wait, retreat = nil, nil, nil
for _, event in ipairs(events) do
    if event.kind == "supply/low" then low = event end
    if event.kind == "travel/wait" then wait = event end
    if event.kind == "supply/retreat" then retreat = event end
end
assert(low and low.data.goal == nil and low.data.safe_map == 1,
    "safe_map-only plans must still publish the confirmed low-supply facts")
assert(wait and wait.data.reason == "supply_low" and wait.data.goal == nil
    and wait.data.safe_map == 1 and wait.data.retreat == true)
assert(retreat and retreat.data.result == "started" and ctx.state.travel,
    "safe_map-only plans must hand dangerous-map low supply to retreat")

ctx.state.travel, ctx.state.supply_retreat = nil, nil
ctx.state.bot.phase = "recover"
ctx.game.world.scene_generation = 4
ctx.tick.time, check_result, events = 31, {status="error",reason="invalid_config"}, {}
assert(tick(ctx) == nil and not ctx.state.travel and not ctx.state.supply_retreat)
assert(events[#events].kind == "supply/error" and events[#events].data.reason == "invalid_config",
    "safe_map-only invalid config must block without fabricating a retreat")
ctx.game.inventory.status, ctx.tick.time, check_result, events = "unavailable", 32, nil, {}
assert(tick(ctx) == nil and not ctx.state.travel and not ctx.state.supply_retreat)
assert(events[#events].kind == "supply/error" and events[#events].data.reason == "inventory_unavailable",
    "safe_map-only unknown inventory must block without fabricating a retreat")
io.open, io_module.poll, io_module.publish, io_module.event = old_open, old_poll, old_publish, old_event
supply.current, travel.load_route, travel.new, travel.step, sustain.step = old_check, old_load, old_new, old_step, old_sustain
idle.step = old_idle_step
print("travel supply guard tests passed")
