package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local crossmap, travel, bot_io = require("lib.follow_crossmap"), require("lib.travel"), require("lib.io")
local old_event, old_load, old_new, old_step, old_stop = bot_io.event, travel.load_route, travel.new, travel.step, travel.stop
local old_open, old_rename, old_remove = io.open, os.rename, os.remove
local files, events, stops, steps = {}, {}, 0, 0
io.open = function(path, mode)
    if not path:match("^/cross/") then return old_open(path, mode) end
    if mode == "w" then
        local data = ""
        return {write = function(_, ...) for _, s in ipairs({...}) do data = data .. s end; return true end,
            close = function() files[path] = data; return true end}
    end
    if not files[path] then return nil end
    return {lines = function() return files[path]:gmatch("[^\n]+") end,
        read = function() return files[path]:match("^[^\n]+") end, close = function() return true end}
end
os.rename = function(a, b) files[b], files[a] = files[a], nil; return true end
os.remove = function(path) files[path] = nil; return true end
bot_io.event = function(_, kind, data) events[#events + 1] = {kind = kind, data = data}; return true end
travel.load_route = function() return {{map = 1}}, 2 end
travel.new = function(legs, goal) return {legs = legs, goal = goal} end
travel.step = function() steps = steps + 1; return "running" end
travel.stop = function() stops = stops + 1 end
local ctx = {tick = {time = 0, script_id = "session"}, state = {bot_root = "/cross", bot = {
    mode = "follow", target = "Alice", config = {owner_name = "Alice"}}},
    game = {player = {stop = function() stops = stops + 1 end}}}
local world = {ready = true, map_id = 1, owner = {present = false}}
assert(not crossmap.step(ctx, world) and not files["/cross/follow-find.request"])
ctx.tick.time = 29; crossmap.step(ctx, world); assert(not files["/cross/follow-find.request"])
ctx.tick.time = 30; crossmap.step(ctx, world)
local request = assert(files["/cross/follow-find.request"])
local id = assert(request:match("id=([^\n]+)"))
assert(request:match("target=Alice"))
ctx.tick.time = 100; crossmap.step(ctx, world); assert(files["/cross/follow-find.request"] == request)
files["/cross/follow-find.result"] = "id=old\ntarget=Alice\nstatus=route_ready\nfrom=1\ngoal=2\n"
crossmap.step(ctx, world); assert(steps == 0)
files["/cross/follow-find.result"] = "id=" .. id .. "\ntarget=Alice\nstatus=route_ready\nfrom=1\ngoal=2\n"
assert(crossmap.step(ctx, world) and steps == 1 and not files["/cross/follow-find.result"])
world.owner = {present = true}; assert(not crossmap.step(ctx, world) and not ctx.state.follow_crossmap and stops >= 2)
world.owner = {present = false}; ctx.tick.time = 101; crossmap.step(ctx, world)
ctx.tick.time = 131; crossmap.step(ctx, world)
local id2 = files["/cross/follow-find.request"]:match("id=([^\n]+)"); assert(id2 ~= id)
files["/cross/follow-find.result"] = "id=" .. id2 .. "\ntarget=Alice\nstatus=timeout\n"
crossmap.step(ctx, world); assert(ctx.state.bot.last_error == "follow_find_timeout")
ctx.tick.time = 500; crossmap.step(ctx, world); assert(ctx.state.follow_crossmap.id == id2)
ctx.state.bot.target = "Bob"; crossmap.step(ctx, world); assert(not ctx.state.follow_crossmap)
ctx.state.bot.target = "Alice"; world.owner = nil; crossmap.step(ctx, world); assert(not ctx.state.follow_crossmap)
io.open, os.rename, os.remove = old_open, old_rename, old_remove
bot_io.event, travel.load_route, travel.new, travel.step, travel.stop = old_event, old_load, old_new, old_step, old_stop
print("follow crossmap tests passed")
