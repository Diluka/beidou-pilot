package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local crossmap, travel, bot_io = require("legacy.lib.follow_crossmap"), require("legacy.lib.travel"), require("lib.io")
local old_event, old_load, old_new, old_step, old_stop = bot_io.event, travel.load_route, travel.new, travel.step, travel.stop
local old_open, old_rename, old_remove = io.open, os.rename, os.remove
local files, events, stops, steps = {}, {}, 0, 0
local travel_status, travel_reason = "running", nil
io.open = function(path, mode)
    if not path:match("^/cross/") then return old_open(path, mode) end
    if mode == "w" then
        local data = ""
        return {write = function(_, ...) for _, s in ipairs({...}) do data = data .. s end; return true end,
            close = function() files[path] = data; return true end}
    end
    if not files[path] then return nil end
    return {lines = function() return files[path]:gmatch("[^\n]+") end,
        read = function(_, format) return format == "*a" and files[path] or files[path]:match("^[^\n]+") end,
        close = function() return true end}
end
os.rename = function(a, b) files[b], files[a] = files[a], nil; return true end
os.remove = function(path) files[path] = nil; return true end
bot_io.event = function(_, kind, data) events[#events + 1] = {kind = kind, data = data}; return true end
travel.load_route = function() return {{map = 1}}, 2 end
travel.new = function(legs, goal) return {legs = legs, goal = goal} end
travel.step = function() steps = steps + 1; return travel_status, travel_reason end
travel.stop = function() stops = stops + 1 end
local ctx = {tick = {time = 0, script_id = "session-1"}, state = {bot_root = "/cross", bot = { behavior_kind = "follow", target = "Alice", config = {owner_name = "Alice"}}},
    game = {player = {stop = function() stops = stops + 1 end}}}
local world = {ready = true, map_id = 1, owner = {present = false}}
local function request(start)
    ctx.tick.time = start; crossmap.step(ctx, world)
    ctx.tick.time = start + 30; crossmap.step(ctx, world)
    local data = assert(files["/cross/follow-find.request"])
    assert(files["/cross/follow-find.active"] == data)
    return assert(data:match("id=([^\n]+)"))
end
local function result(id, status)
    files["/cross/follow-find.result"] = "id=" .. id .. "\ntarget=Alice\nstatus=" .. status .. "\nfrom=1\ngoal=2\n"
end
files["/cross/follow-find.active"], files["/cross/follow-find.request"], files["/cross/follow-find.result"] = "old", "old", "old"
ctx.tick.time = 0; crossmap.step(ctx, world)
assert(not files["/cross/follow-find.active"] and not files["/cross/follow-find.request"] and not files["/cross/follow-find.result"])
ctx.tick.time = 0.5; crossmap.step(ctx, world); assert(not files["/cross/follow-find.request"])
local id = request(0)
result("old", "route_ready"); crossmap.step(ctx, world); assert(steps == 0)
files["/cross/route.follow.json"] = '{"request_id":"' .. id .. '"}'
ctx.tick.time = 44.999
result(id, "route_ready"); assert(crossmap.step(ctx, world) and steps == 1)
assert(not files["/cross/follow-find.active"] and not files["/cross/follow-find.result"])
local active_travel=ctx.state.follow_crossmap.travel
for _,t in ipairs({45.5,48,54}) do
    ctx.tick.time=t
    assert(crossmap.step(ctx,world) and ctx.state.follow_crossmap.travel==active_travel
        and not ctx.state.follow_crossmap.failed, "airborne recovery stays in running travel")
end
world.owner = {present = true}; crossmap.step(ctx, world); assert(not ctx.state.follow_crossmap and stops >= 2)
world.owner = {present = false}; local id2 = request(31); assert(id2 ~= id)
result(id2, "timeout"); crossmap.step(ctx, world); assert(ctx.state.bot.last_error == "follow_find_timeout")
ctx.tick.time = 500; crossmap.step(ctx, world); assert(ctx.state.follow_crossmap.id == id2)
ctx.state.bot.target = "Bob"; crossmap.step(ctx, world); assert(not ctx.state.follow_crossmap)
ctx.state.bot.target = "Alice"; local id3 = request(501)
ctx.state.bot.phase, ctx.state.bot.behavior_kind = nil, "idle"; crossmap.step(ctx, world)
assert(not files["/cross/follow-find.active"] and not files["/cross/follow-find.request"])
ctx.state.bot.phase, ctx.state.bot.behavior_kind = nil, "follow"; local id4 = request(532); assert(id4 ~= id3)
result(id3, "route_ready"); ctx.tick.time = 577; crossmap.step(ctx, world)
assert(ctx.state.bot.last_error == "follow_find_response_timeout" and not files["/cross/follow-find.active"])
-- A restarted Lua session receives a distinct host session id.
ctx.tick.script_id = "session-2"
ctx.state.follow_crossmap, ctx.state.follow_crossmap_initialized = nil, nil
local id5 = request(600); assert(id5 ~= id4)
files["/cross/route.follow.json"] = '{"request_id":"' .. id4 .. '"}'
result(id5, "route_ready"); crossmap.step(ctx, world); assert(ctx.state.bot.last_error == "follow_find_route_unavailable")
ctx.state.follow_crossmap_defer = true; crossmap.step(ctx, world)
local id6 = request(631); files["/cross/route.follow.json"] = '{"request_id":"' .. id6 .. '"}'
result(id6, "route_ready"); crossmap.step(ctx, world)
travel_status, travel_reason = "failed", "portal_timeout"
ctx.tick.time = 662; crossmap.step(ctx, world); assert(ctx.state.bot.last_error == "follow_find_portal_timeout")
ctx.state.follow_crossmap_defer = true; crossmap.step(ctx, world)
travel_status, travel_reason = "running", nil
local id7 = request(663); files["/cross/route.follow.json"] = '{"request_id":"' .. id7 .. '"}'
result(id7, "route_ready"); crossmap.step(ctx, world)
travel_status = "done"; world.map_id = 2; ctx.tick.time = 694; crossmap.step(ctx, world)
ctx.tick.time = 724; crossmap.step(ctx, world); assert(ctx.state.bot.last_error == "follow_find_owner_not_found")
world.owner = {present = true}; crossmap.step(ctx, world); assert(ctx.state.bot.last_error == nil)
world.owner = {present = false}; ctx.tick.script_id = nil
ctx.tick.time = 725; crossmap.step(ctx, world); ctx.tick.time = 755; crossmap.step(ctx, world)
assert(ctx.state.bot.last_error == "follow_find_session_unavailable" and not files["/cross/follow-find.active"])
-- A matching route result at the deadline is expired before it can produce input.
ctx.tick.script_id = "deadline"
ctx.state.follow_crossmap_defer = true; crossmap.step(ctx, world)
world.map_id = 1
local deadline_id = request(800)
files["/cross/route.follow.json"] = '{"request_id":"' .. deadline_id .. '"}'
result(deadline_id, "route_ready")
local before_steps, before_stops = steps, stops
ctx.tick.time = 845; crossmap.step(ctx, world)
assert(ctx.state.bot.last_error == "follow_find_response_timeout" and steps == before_steps and stops == before_stops)
assert(not files["/cross/follow-find.active"])
-- Default follow may select the configured owner by character id, but Find always uses the name.
ctx.state.follow_crossmap_defer = true; crossmap.step(ctx, world)
ctx.state.bot.config.owner_character_id = 123
ctx.state.bot.target = "123"
ctx.game.scene = {players_complete = false, players = {{character_id = 123, name = "Alice"}}}
world.owner = {present = true}; crossmap.step(ctx, world)
world.owner = {present = false}; ctx.tick.time = 860; crossmap.step(ctx, world)
assert(ctx.state.bot.last_error == "follow_find_owner_identity_unverified" and not files["/cross/follow-find.request"])
ctx.game.scene = {players_complete = true, players = {{character_id = 123, name = "Other"}}}
world.owner = {present = true}; assert(crossmap.step(ctx, world))
assert(ctx.state.bot.last_error == "follow_find_owner_identity_unverified")
world.owner = {present = false}; ctx.tick.time = 861; crossmap.step(ctx, world)
assert(ctx.state.bot.last_error == "follow_find_owner_identity_unverified" and not files["/cross/follow-find.request"])
ctx.game.scene.players = {{character_id = 123, name = "Alice"}}
world.owner = {present = true}; crossmap.step(ctx, world)
ctx.game.scene.players = {}; world.owner = {present = false}
local numeric_id = request(900)
assert(files["/cross/follow-find.request"]:match("target=Alice\n"))
files["/cross/route.follow.json"] = '{"request_id":"' .. numeric_id .. '"}'
travel_status, travel_reason = "running", nil
result(numeric_id, "route_ready")
before_steps = steps
assert(crossmap.step(ctx, world) and steps == before_steps + 1)
ctx.state.bot.target = "124"; crossmap.step(ctx, world)
assert(not ctx.state.follow_crossmap and not files["/cross/follow-find.active"])
ctx.state.bot.target = "123"; ctx.tick.time = 931; crossmap.step(ctx, world)
assert(ctx.state.bot.last_error == "follow_find_owner_identity_unverified" and not files["/cross/follow-find.request"])
-- A new matching observation binds again; changing either configured identity invalidates it.
ctx.game.scene.players = {{character_id = 123, name = "Alice"}}
world.owner = {present = true}; crossmap.step(ctx, world)
ctx.game.scene.players = {}; world.owner = {present = false}
ctx.state.bot.config.owner_character_id = 124; ctx.state.bot.target = "124"; crossmap.step(ctx, world)
assert(ctx.state.bot.last_error == "follow_find_owner_identity_unverified" and not files["/cross/follow-find.request"])
ctx.state.bot.target = "125"
ctx.tick.time = 1000; crossmap.step(ctx, world); ctx.tick.time = 1030; crossmap.step(ctx, world)
assert(not ctx.state.follow_crossmap and not files["/cross/follow-find.request"])
ctx.state.bot.config.owner_character_id, ctx.state.bot.target = 0, "0"
ctx.tick.time = 1040; crossmap.step(ctx, world); ctx.tick.time = 1070; crossmap.step(ctx, world)
assert(not ctx.state.follow_crossmap and not files["/cross/follow-find.request"])
ctx.state.bot.config.owner_character_id, ctx.state.bot.config.owner_name, ctx.state.bot.target = 123, "", "123"
ctx.tick.time = 1080; crossmap.step(ctx, world); ctx.tick.time = 1110; crossmap.step(ctx, world)
assert(not ctx.state.follow_crossmap and not files["/cross/follow-find.request"])
-- Owner 配置已退役：follow target 本身就是查询身份。
files["/cross/follow-find.active"], files["/cross/follow-find.request"], files["/cross/follow-find.result"] = nil, nil, nil
ctx.state.bot.config = {}
ctx.state.bot.target = "Ownerless"
ctx.state.follow_crossmap = nil
ctx.tick.time = 2000; crossmap.step(ctx, world); ctx.tick.time = 2030; crossmap.step(ctx, world)
assert((files["/cross/follow-find.request"] or ""):match("target=Ownerless"))
assert(ctx.state.follow_crossmap and not ctx.state.follow_crossmap.failed)

-- 近距离 owner 刚消失：只做 0.5s 防抖，立即查询，而不是等 30s。
files["/cross/follow-find.active"], files["/cross/follow-find.request"], files["/cross/follow-find.result"] = nil, nil, nil
ctx.state.bot.config = {owner_name = "Alice"}
ctx.state.bot.target = "Alice"
ctx.state.bot.phase, ctx.state.bot.behavior_kind = nil, "follow"
ctx.state.follow_crossmap = nil
world.owner = {present = true, distance = 50}
ctx.tick.time = 1500; crossmap.step(ctx, world)
world.owner = {present = false}
ctx.tick.time = 1500.1; crossmap.step(ctx, world)
assert(not files["/cross/follow-find.request"])
ctx.tick.time = 1500.7; crossmap.step(ctx, world)
assert((files["/cross/follow-find.request"] or ""):match("target=Alice"))

-- Exercise the real main command loop, including stale observation after a command.
local old_poll, old_publish = bot_io.poll, bot_io.publish
local commands = {}
bot_io.poll = function() local result = commands; commands = {}; return result end
bot_io.publish = function() return true end
local main_file = assert(old_open("bot/legacy/main.lua"))
local main = assert(load(main_file:read("*a") .. "\nreturn main"))(); main_file:close()
local player = {status = function() return {slots = {item = {}}, held = {}} end,
    stop = function() stops = stops + 1; return true end, move = function() return true end,
    skill = function() return true end}
local main_ctx = {tick = {time = 0, script_id = "main-session"}, state = {bot_root = "/cross",
    bot = { behavior_kind = "follow", target = "Alice", config = {owner_name = "Alice", metrics_enabled = 0}, player = player}},
    scene = {}, game = {player = player, world = {ready = true, map_id = 1, scene_generation = 1},
    character = {x = 1, y = 1, hp = 10, max_hp = 10, mp = 10, max_mp = 10},
    scene = {players = {}, players_complete = true}, inventory = {items = {}}}}
main(main_ctx); main_ctx.tick.time = 30; main(main_ctx)
assert(files["/cross/follow-find.active"])
commands = {{_ok = true, kind = "stop", id = "stop", source = "host"}}
main_ctx.tick.time = 31; main(main_ctx)
assert(not files["/cross/follow-find.active"] and not main_ctx.state.follow_crossmap)
commands = {{_ok = true, kind = "follow", target = "Alice", id = "again", source = "host"}}
main_ctx.tick.time = 32; main(main_ctx); assert(not main_ctx.state.follow_crossmap)
main_ctx.tick.time = 33; main(main_ctx); main_ctx.tick.time = 63; main(main_ctx)
local active = assert(files["/cross/follow-find.active"])
commands = {{_ok = true, kind = "follow", target = "Bob", id = "switch", source = "host"}}
main_ctx.tick.time = 64; main(main_ctx)
assert(not files["/cross/follow-find.active"] and not main_ctx.state.follow_crossmap and active)
bot_io.poll, bot_io.publish = old_poll, old_publish
io.open, os.rename, os.remove = old_open, old_rename, old_remove
bot_io.event, travel.load_route, travel.new, travel.step, travel.stop = old_event, old_load, old_new, old_step, old_stop
print("follow crossmap tests passed")
