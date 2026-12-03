package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local io_module, supply = require("lib.io"), require("lib.supply")
local sustain, travel = require("lib.sustain"), require("lib.travel")
local old_open, old_poll, old_publish, old_event = io.open, io_module.poll, io_module.publish, io_module.event
local old_check, old_sustain, old_load = supply.current, sustain.step, travel.load_route
local events, requests, route_loads, stops = {}, 0, 0, 0
local plan = "safe_map=100000000\n"
io.open = function(path, mode)
    if path == "/test/plan.conf" then
        return {read=function() return plan end, close=function() end}
    end
    return old_open(path, mode)
end
io_module.poll = function() return {} end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events + 1] = {kind=kind, data=data}; return true end
supply.current = function() return {status="low", reason="low", items={{kind="red", quantity=0}}} end
sustain.step = function() return false end
travel.load_route = function() route_loads = route_loads + 1 end

local player_status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local ctx = {tick={time=0, script_id="scroll-session"}, state={bot_root="/test", bot={ behavior_kind = "hunt", config={}}},
    scene={terrain={status="unavailable"}}, game={
        character={x=50,y=100,hp=10, max_hp=10, mp=10, max_mp=10, on_ground=true, action_idle=true},
        world={ready=true, map_id=100030000, scene_generation=1}, scene={},
        inventory={status="ok", items={{inventory_type=2, slot=1, item_id=2030004, quantity=2}}},
        player={
            stop=function() stops=stops+1 end, move=function() end,
            jump=function(held) assert(held == false) end,
            attack=function(held) assert(held == false) end,
            pickup=function(held) assert(held == false) end,
            skill=function(id) assert(id == nil) end,
            use_item=function(id) assert(id == nil) end,
            status=function() return {busy=player_status.busy, blocked_reason=player_status.blocked_reason,
                held={}, slots={item={}, transaction=player_status}} end,
            return_scroll=function(id)
                assert(id == 2030004)
                requests = requests + 1
                player_status = {input_action="return_scroll", busy=false, dispatched=false, reason="native_input_held"}
                return true
            end,
        },
    }}
ctx.state.bot.player = ctx.game.player
local file = assert(io.open("bot/main.lua")); local tick = assert(load(file:read("*a") .. "\nreturn main"))(); file:close()
assert(tick(ctx) == nil and requests == 1 and route_loads == 0 and stops > 0)
assert(events[#events].kind == "supply/return_scroll" and events[#events].data.result == "requested")
ctx.tick.time = 1
player_status = {input_action="return_scroll", busy=false, dispatched=true, reason="native_dispatched", feedback_session_id="scroll-session"}
assert(tick(ctx) == nil and requests == 1 and route_loads == 0)
ctx.tick.time = 2
plan = "safe_map=102000000\n"
ctx.game.world.map_id, ctx.game.world.scene_generation = 100000000, 2
ctx.game.inventory.items[1].quantity = 1
assert(tick(ctx) == "done" and requests == 1 and route_loads == 0,
    "an admitted scroll keeps its verified target when plan.conf changes")
assert(events[#events].kind == "supply/retreat" and events[#events].data.result == "arrived"
    and events[#events].data.goal == 100000000)

plan = "safe_map=100000000\n"
supply.current = function() return {status="error", reason="invalid_config", items={}} end
player_status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local ctx2 = {tick={time=10, script_id="invalid-supply-session"},
    state={bot_root="/test", bot={ behavior_kind = "hunt", config={}}}, scene={terrain={status="unavailable"}}, game={
        character=ctx.game.character, world={ready=true, map_id=100030000, scene_generation=3}, scene={},
        inventory={status="ok", items={{inventory_type=2, slot=1, item_id=2030004, quantity=1}}},
        player=ctx.game.player,
    }}
ctx2.state.bot.player = ctx2.game.player
local before = requests
assert(tick(ctx2) == nil and requests == before and route_loads == 0,
    "invalid supply state must not start a route or spend a scroll")
local unknown
for _, event in ipairs(events) do
    if event.kind == "supply/error" and event.data.session_id == "invalid-supply-session" then unknown = event.data end
end
assert(unknown and unknown.reason == "invalid_config" and not ctx2.state.supply_retreat,
    "unknown stock must not create a supply handoff")

supply.current = function() return {status="low", reason="low", items={{kind="red", quantity=0}}} end
player_status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local ctx3 = {tick={time=20, script_id="same-scene-session"},
    state={bot_root="/test", bot={ behavior_kind = "hunt", config={}}}, scene={terrain={status="unavailable"}}, game={
        character=ctx.game.character, world={ready=true, map_id=100030000, scene_generation=4}, scene={},
        inventory={status="ok", items={{inventory_type=2, slot=1, item_id=2030004, quantity=1}}},
        player=ctx.game.player,
    }}
ctx3.state.bot.player = ctx3.game.player
assert(tick(ctx3) == nil and requests == before + 1 and route_loads == 0)
ctx3.tick.time = 21
ctx3.game.world.map_id = 100000000
assert(tick(ctx3) == nil and route_loads == 0, "same-scene target map must not be reported as arrived")
assert(events[#events].kind == "supply/retreat" and events[#events].data.result == "failed")

player_status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local ctx4 = {tick={time=30, script_id="unknown-generation-session"},
    state={bot_root="/test", bot={ behavior_kind = "hunt", config={}}}, scene={terrain={status="unavailable"}}, game={
        character=ctx.game.character, world={ready=true, map_id=100030000, scene_generation=5}, scene={},
        inventory={status="ok", items={{inventory_type=2, slot=1, item_id=2030004, quantity=1}}},
        player=ctx.game.player,
    }}
ctx4.state.bot.player = ctx4.game.player
assert(tick(ctx4) == nil and requests == before + 2 and route_loads == 0)
ctx4.tick.time = 31
ctx4.game.world.map_id, ctx4.game.world.scene_generation = 100000000, nil
assert(tick(ctx4) == nil and route_loads == 0, "unknown scene generation must not confirm scroll arrival")

io.open, io_module.poll, io_module.publish, io_module.event = old_open, old_poll, old_publish, old_event
supply.current, sustain.step, travel.load_route = old_check, old_sustain, old_load
print("supply scroll tests passed")
