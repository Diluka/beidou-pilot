package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local io_module, travel = require("lib.io"), require("legacy.lib.travel")
local old_open, old_poll, old_publish, old_event = io.open, io_module.poll, io_module.publish, io_module.event
local old_load, old_new, old_step, old_stop = travel.load_route, travel.new, travel.step, travel.stop
local events, commands, stops, route, plan = {}, {}, 0, false, "hunt_map=2\n"
io.open = function(path, mode)
    if path == "/test/plan.conf" then
        return {read = function() return plan end, close = function() end}
    end
    return old_open(path, mode)
end
io_module.poll = function() local result = commands; commands = {}; return result end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events + 1] = {kind = kind, data = data}; return true end
travel.load_route = function() if route then return {{map = 1, x = 50, y = 100}}, 2 end end
travel.new = function(legs, goal) return {legs = legs, goal = goal} end
travel.step = function(_, _, world)
    if world.map_id == 2 then return "done", nil, {kind = "done"} end
    return "running"
end
travel.stop = function(_, ctx) ctx.game.player.stop() end
local ctx = {tick = {time = 0}, state = {bot_root = "/test", bot = { behavior_kind = "hunt", config = {}}},
    scene = {terrain = {status = "available", navigation = dofile("bot/test/fixtures/synthetic.lua").navigation}},
    game = {character = {x = 50, y = 100, on_ground = true, hp = 50, max_hp = 50, mp = 10, max_mp = 10},
        world = {ready = true, map_id = 1, scene_generation = 1}, scene = {players = {}, mobs = {}, drops = {}},
        inventory = {items = {}}, player = {status = function() return {slots = {item = {}}, held = {}} end,
            stop = function() stops = stops + 1; return true end,
            move = function() end, skill = function() end}}}
ctx.state.bot.player = ctx.game.player
local file = assert(old_open("bot/legacy/main.lua")); local tick = assert(load(file:read("*a") .. "\nreturn main"))(); file:close()
tick(ctx)
assert(events[#events].kind == "travel/wait" and events[#events].data.reason == "route_unavailable")
assert(stops > 0 and not ctx.state.hunt_action)
route = true; ctx.tick.time = 1; tick(ctx)
assert(ctx.state.travel and events[#events].kind == "travel/start")
ctx.game.world.map_id = 2; ctx.game.world.scene_generation = 2; ctx.tick.time = 2; tick(ctx)
assert(not ctx.state.travel and events[#events].kind == "travel/done")
ctx.game.world.map_id = 1; ctx.game.world.scene_generation = 3; ctx.tick.time = 3; tick(ctx)
assert(ctx.state.travel)
commands = {{_ok = true, kind = "stop", id = "stop", source = "host"}}
ctx.tick.time = 4; local before = stops; tick(ctx)
assert(not ctx.state.travel and stops > before, "stop releases travel input")
ctx.tick.time = 5; tick(ctx)
assert(not ctx.state.travel, "explicit stop must not restart travel")
ctx.state.travel_suspended = nil
ctx.state.bot.phase, ctx.state.bot.behavior_kind = nil, "idle"
ctx.tick.time = 6; tick(ctx)
assert(ctx.state.travel, "idle resumes travel to bound map")
local count = #events
ctx.tick.time = 7; tick(ctx)
assert(ctx.state.travel and #events == count, "running travel must not restart")
ctx.game.world.map_id = 2; ctx.game.world.scene_generation = 4; ctx.tick.time = 8; tick(ctx)
assert(not ctx.state.travel and mode_of(ctx.state.bot) == "idle", "idle remains idle after travel")
plan = ""; ctx.game.world.map_id = 1; ctx.game.world.scene_generation = 5; ctx.tick.time = 9; tick(ctx)
assert(not ctx.state.travel, "missing plan must not start travel")

-- R1e-2：绑定回图由 navigate 会话自主执行；主控发布请求事实并按 id 消费结果。
local nav_request, published, result, main_steps = nil, nil, nil, 0
local worker = {status = "running", control_released = false}
ctx.tick.script_id = "controller"
ctx.tick.session_status = function(id) assert(id == "nav"); return worker end
-- R5：会话身份只来自插件主机的 bot.sessions 事实，不再接受 context.behavior_sessions。
ctx.shared = {read = function(topic)
    if topic == "bot.sessions" then
        return {value = {managed = "1", navigate = "nav"}}
    end
    if topic == "bot.navigate_result" then return result end
    if topic == "bot.supply_status" then return {session_id = "resident-supply", value = {
        status = "not_configured", reason = "not_configured", character_id = 7,
        map_id = ctx.game.world.map_id, scene_generation = ctx.game.world.scene_generation}} end
end, publish = function(topic, value)
    if topic == "bot.navigate_request" then nav_request = value end
    if topic == "bot.controller_context" then published = value end
    return true
end}
ctx.state.bot.config = {resident_equipment_enabled = 0, resident_ap_enabled = 0, resident_sp_enabled = 0}
ctx.game.character.id = 7
travel.step = function() main_steps = main_steps + 1; return "running" end
plan = "hunt_map=2\nroute=/work/bot/route.json\n"
ctx.tick.time = 10; tick(ctx)
local trip = assert(ctx.state.binding_nav)
assert(not ctx.state.travel and main_steps == 0 and nav_request ~= nil
    and nav_request.id == trip.id and nav_request.kind == "bound" and nav_request.target == "2"
    and published.delegate_session_id == nil and published.kind == "navigate",
    "main must publish a bound navigate request and wait for the autonomous session")
ctx.tick.time = 11; tick(ctx)
assert(ctx.state.binding_nav == trip and main_steps == 0, "running navigate session owns the binding")
result = {value = {request_id = "unrelated", status = "arrived"}}
ctx.tick.time = 12; tick(ctx)
assert(ctx.state.binding_nav == trip, "an unrelated request id must not finish the binding")
ctx.game.world.map_id, ctx.game.world.scene_generation = 2, 6
result.value = {request_id = trip.id, status = "arrived"}
ctx.tick.time = 13; tick(ctx)
assert(not ctx.state.binding_nav and main_steps == 0, "bound arrival releases the request without main travel")

io.open, io_module.poll, io_module.publish, io_module.event = old_open, old_poll, old_publish, old_event
travel.load_route, travel.new, travel.step, travel.stop = old_load, old_new, old_step, old_stop
print("map binding tests passed")
