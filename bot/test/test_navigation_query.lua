package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local query = require("lib.navigation.query")
local route = require("lib.navigation.route")

-- 模拟 Wine 文件交接（rename 不能覆盖已有目标），不读写任何运行目录。
local open, rename, remove = io.open, os.rename, os.remove
local files = {}
local request, result = "test/agent-routes.request", "test/agent-routes.result"
io.open = function(path, mode)
    if mode == "rb" and not files[path] then return end
    local file = {}
    if mode == "wb" then files[path] = "" end
    function file:write(...)
        files[path] = files[path] .. table.concat({...})
        return true
    end
    function file:read(format)
        if format == "*l" then return files[path]:match("^([^\n]*)") end
        assert(format == "*a")
        return files[path]:match("^[^\n]*\n(.*)$")
    end
    function file:close() return true end
    return file
end
os.rename = function(source, destination)
    if files[destination] then return false end
    files[destination], files[source] = files[source], nil
    return true
end
os.remove = function(path)
    files[path] = nil
    return true
end

local world = {ready = true, instance_id = "native-1", scene_generation = 4, map_id = 100}
local context = {
    state = {bot_root = "test"}, game = {world = world, character = {id = 7}},
    tick = {time = 1, script_id = string.rep("a", 32)},
}
local function expect(state, reason)
    local value, actual = query.poll(context, state)
    assert(not value and actual == reason, tostring(actual))
end

assert(not query.new(context, 100, {}))
assert(not query.new(context, 100, {0}))
assert(not query.new(context, 999, {1}))
local too_many = {}
for i = 1, 65 do too_many[i] = i end
assert(not query.new(context, 100, too_many))
local state = assert(query.new(context, 100, {101000000, 101000000, 2, 100}))
assert(files[request]:match("^R1\tnative%-1\ta+\t7\t4\t100\t%d+\t1\tbatch\t101000000\t2\t100\n$"))
expect(state, "pending")
files[result] = "other\nG\t101000000\nend\n"
expect(state, "pending")
files[result] = files[request] .. "G\t101000000\nT\t101000000\t800\ttown\nG\t2\nG\t100\nend\n"
local batch = assert(query.poll(context, state))
assert(batch[101000000].teleports[1].price == 800 and batch[101000000].teleports[1].hops == 0)
assert(not route.plan(100, 2, batch[2]))
assert(route.plan(100, 100, batch[100]).cost == 0)

local full = assert(query.new(context, 100, {5}))
assert(files[request]:match("\tfull\t5\n$"))
query.cancel(state)
expect(state, "route_cancelled")
expect(full, "pending")
files[result] = files[request] .. "G\t5\nL\t100\t2\teast\t-1,2;3,4\t9,10\nL\t2\t3\tup\t0,1\t\n"
    .. "L\t3\t5\tnorth\t1,2\t\nT\t101000000\t800\ttown\nL\t101000000\t5\twest\t-3,0\t\nend\n"
local data = assert(query.poll(context, full))[5]
local first = data.routes[1][1]
assert(first.portal_at[1][1] == -1 and first.portal_at[2][2] == 4 and first.receiver_at[1][2] == 10)
assert(data.teleports[1].hops == 1 and data.teleports[1].remaining[1].portal == "west")
assert(route.plan(100, 5, data).cost == 3)
data.teleport_ready, data.mesos = true, 800
assert(route.plan(100, 5, data).cost == 2)
world.scene_generation = 5
expect(full, "route_owner_changed")
assert(not files[request])

-- 角色仍在废都即可查从阿里安特返程；方向、票价和授权均由使用方判断。
local home, shop = 103000000, 260000000
world.map_id = home
for _, invalid in ipairs({0, -1, 1.5, 999999999, "260000000"}) do
    assert(not query.new(context, home, {home}, {quote_from = invalid}))
end
assert(not query.new(context, home, {home, 5}, {quote_from = shop}))
assert(not query.new(context, home, {home}, {quote_from = shop, batch = true}))
assert(not query.new(context, shop, {home}, {quote_from = shop}))
assert(not files[request])
local quote = assert(query.new(context, home, {home}, {quote_from = shop}))
assert(files[request]:match("\t7\t5\t103000000\t%d+\t%d+\tquote\t260000000\t103000000\n$"))
files[result] = files[request] .. "G\t103000000\nT\t103000000\t800\ttown\nend\n"
local back = assert(query.poll(context, quote))[home]
assert(#back.routes == 0 and back.teleports[1].price == 800 and not route.plan(shop, home, back))
back.teleport_ready, back.mesos = true, 800
assert(route.plan(shop, home, back).mesos == 800)
world.map_id = shop
expect(quote, "route_owner_changed")
world.map_id = 100
local walk = assert(query.new(context, 100, {5}, {quote_from = 6}))
files[result] = files[request] .. "G\t5\nL\t6\t5\twest\t-1,2\t\n"
    .. "T\t101000000\t800\ttown\nL\t101000000\t5\teast\t1,2\t\nend\n"
local options = assert(query.poll(context, walk))[5]
assert(options.routes[1][1].from == 6 and options.teleports[1].remaining[1].from == 101000000)
local wrong = assert(query.new(context, 100, {5}, {quote_from = 6}))
files[result] = files[request] .. "G\t5\nL\t100\t5\teast\t1,2\t\nend\n"
expect(wrong, "invalid_route_response")

for _, text in ipairs({
    "return {}\n", "G\t5\n", "G\t9\nend\n", "G\t5\nL\t100\t4\teast\t1,2\t\nend\n",
    "G\t5\nT\t101000000\t800\ttown\nend\n", "G\t5\nL\t100\t5\teast\t1,a\t\nend\n",
}) do
    local bad = assert(query.new(context, 100, {5}))
    files[result] = files[request] .. text
    expect(bad, "invalid_route_response")
end
local failed = assert(query.new(context, 100, {5}, {batch = true}))
assert(files[request]:match("\tbatch\t5\n$"))
files[result] = files[request] .. "error\tnative_observation_timeout\n"
expect(failed, "native_observation_timeout")
local expired = assert(query.new(context, 100, {5}))
context.tick.time = 91
expect(expired, "route_timeout")
local changed = assert(query.new(context, 100, {5}))
context.game.character.id = 8
expect(changed, "route_owner_changed")
io.open, os.rename, os.remove = open, rename, remove
