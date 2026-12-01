package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local io_module, supply = require("lib.io"), require("lib.supply")
local sustain, travel = require("lib.sustain"), require("lib.travel")
local old_open, old_poll, old_publish, old_event = io.open, io_module.poll, io_module.publish, io_module.event
local old_check, old_sustain, old_load = supply.check, sustain.step, travel.load_route
local events, requests, route_loads, stops = {}, 0, 0, 0
local plan = "safe_map=100000000\n"
local decisions = {}
io.open = function(path, mode)
    if path == "/test/plan.conf" then
        return {read=function() return plan end, close=function() end}
    end
    local request_id = path:match("^/test/supply/decision%.([%w_%-]+)$")
    if request_id then
        local content = decisions[request_id]
        if not content then return nil end
        decisions[request_id] = nil
        return {read=function() return content end, close=function() end}
    end
    return old_open(path, mode)
end
io_module.poll = function() return {} end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events + 1] = {kind=kind, data=data}; return true end
supply.check = function() return {status="low", reason="low", items={{kind="red", quantity=0}}} end
sustain.step = function() return false end
-- The precheck validates the local retreat plan strictly; the admitted return scroll then owns
-- the retreat, so route loading must stop after that validation.
travel.load_route = function(path, strict)
    assert(strict == true)
    route_loads = route_loads + 1
    if path:match("retreat") then
        return {{map=100030000, portal="out00", x=50, y=100}}, 100000000
    end
end

local function last(kind)
    for i=#events,1,-1 do if events[i].kind==kind then return events[i].data end end
end

local player_status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local function player()
    return {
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
    }
end
local shared_player = player()
local character = {x=50,y=100,hp=10, max_hp=10, mp=10, max_mp=10, on_ground=true, action_idle=true}
local ctx = {tick={time=0, script_id="scroll-session"}, state={bot_root="/test", bot={mode="hunt", config={}}},
    scene={terrain={status="unavailable"}}, game={
        character=character,
        world={ready=true, map_id=100030000, scene_generation=1}, scene={},
        inventory={status="ok", items={{inventory_type=2, slot=1, item_id=2030004, quantity=2}}},
        player=shared_player,
    }}
ctx.state.bot.player = shared_player
local file = assert(old_open("bot/main.lua")); local tick = assert(load(file:read("*a") .. "\nreturn main"))(); file:close()

-- Automatic low water opens the precheck; the approved decision then admits the return scroll.
assert(tick(ctx) == nil and requests == 0 and route_loads == 0 and stops > 0)
local low = last("supply/low")
assert(low and low.request_id and ctx.state.supply_precheck and not ctx.state.supply_retreat,
    "the automatic trigger must wait for the precheck instead of spending a scroll")
assert(ctx.state.bot.mode == "hunt")
decisions[ctx.state.supply_precheck.request_id] = "ok"
ctx.tick.time = 1
assert(tick(ctx) == nil and requests == 1 and route_loads == 1,
    "an approved precheck must validate the local plan then admit the return scroll")
assert(events[#events].kind == "supply/return_scroll" and events[#events].data.result == "requested")
assert(ctx.state.bot.mode == "retreat" and ctx.state.supply_retreat.scroll)
ctx.tick.time = 2
player_status = {input_action="return_scroll", busy=false, dispatched=true, reason="native_dispatched", feedback_session_id="scroll-session"}
assert(tick(ctx) == nil and requests == 1 and route_loads == 1)
ctx.tick.time = 3
plan = "safe_map=102000000\n"
ctx.game.world.map_id, ctx.game.world.scene_generation = 100000000, 2
ctx.game.inventory.items[1].quantity = 1
assert(tick(ctx) == "done" and requests == 1 and route_loads == 1,
    "an admitted scroll keeps its verified target when plan.conf changes")
assert(events[#events].kind == "supply/retreat" and events[#events].data.result == "arrived"
    and events[#events].data.goal == 100000000)

-- A predictable supply error only publishes supply/error; it must not start a route or scroll.
plan = "safe_map=100000000\n"
supply.check = function() return {status="error", reason="invalid_config", items={}} end
player_status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local ctx2 = {tick={time=10, script_id="invalid-supply-session"},
    state={bot_root="/test", bot={mode="hunt", config={}}}, scene={terrain={status="unavailable"}}, game={
        character=character, world={ready=true, map_id=100030000, scene_generation=3}, scene={},
        inventory={status="ok", items={{inventory_type=2, slot=1, item_id=2030004, quantity=1}}},
        player=shared_player,
    }}
ctx2.state.bot.player = ctx2.game.player
local before, loads_before = requests, route_loads
assert(tick(ctx2) == nil and requests == before and route_loads == loads_before and ctx2.state.bot.mode == "hunt",
    "invalid supply state must not start a route or spend a scroll")
assert(last("supply/error") and last("supply/error").reason == "invalid_config"
    and not ctx2.state.supply_retreat, "invalid supply state must not enter supply_hold")

-- An approved precheck whose scroll admits the retirement still needs scene identity for arrival.
supply.check = function() return {status="low", reason="low", items={{kind="red", quantity=0}}} end
player_status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local ctx3 = {tick={time=20, script_id="same-scene-session"},
    state={bot_root="/test", bot={mode="hunt", config={}}}, scene={terrain={status="unavailable"}}, game={
        character=character, world={ready=true, map_id=100030000, scene_generation=4}, scene={},
        inventory={status="ok", items={{inventory_type=2, slot=1, item_id=2030004, quantity=1}}},
        player=shared_player,
    }}
ctx3.state.bot.player = ctx3.game.player
assert(tick(ctx3) == nil and ctx3.state.supply_precheck and requests == before)
decisions[ctx3.state.supply_precheck.request_id] = "ok"
ctx3.tick.time = 21
loads_before = route_loads
assert(tick(ctx3) == nil and requests == before + 1 and route_loads == loads_before + 1)
ctx3.tick.time = 22
ctx3.game.world.map_id = 100000000
assert(tick(ctx3) == nil and route_loads == loads_before + 1,
    "same-scene target map must not be reported as arrived")
assert(last("supply/return_scroll").result == "failed"
    and last("supply/return_scroll").reason == "unexpected_destination")
assert(last("supply/retreat").result == "failed" and ctx3.state.bot.mode == "supply_hold")

player_status = {input_action=nil, busy=false, blocked_reason=nil, dispatched=false, reason=nil}
local ctx4 = {tick={time=30, script_id="unknown-generation-session"},
    state={bot_root="/test", bot={mode="hunt", config={}}}, scene={terrain={status="unavailable"}}, game={
        character=character, world={ready=true, map_id=100030000, scene_generation=5}, scene={},
        inventory={status="ok", items={{inventory_type=2, slot=1, item_id=2030004, quantity=1}}},
        player=shared_player,
    }}
ctx4.state.bot.player = ctx4.game.player
assert(tick(ctx4) == nil and ctx4.state.supply_precheck and requests == before + 1)
decisions[ctx4.state.supply_precheck.request_id] = "ok"
ctx4.tick.time = 31
loads_before = route_loads
assert(tick(ctx4) == nil and requests == before + 2 and route_loads == loads_before + 1)
ctx4.tick.time = 32
ctx4.game.world.map_id, ctx4.game.world.scene_generation = 100000000, nil
assert(tick(ctx4) == nil and route_loads == loads_before + 1 and requests == before + 2,
    "unknown scene generation must not confirm scroll arrival")
assert(ctx4.state.bot.mode == "retreat" and ctx4.state.supply_retreat.status == "waiting_observation")

io.open, io_module.poll, io_module.publish, io_module.event = old_open, old_poll, old_publish, old_event
supply.check, sustain.step, travel.load_route = old_check, old_sustain, old_load
print("supply scroll tests passed")
