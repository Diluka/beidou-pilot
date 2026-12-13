package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local find = require("lib.navigation.find_player")
local root = assert(arg[1], "pass an empty test directory")
local world = {ready = true, map_id = 100000000.0, scene_generation = 7.0, instance_id = "test"}
local context = {
    state = {bot_root = root}, tick = {time = 0.25, script_id = string.rep("a", 32)},
    game = {world = world, character = {id = 42.0}},
}
local function read(name)
    local file = io.open(root .. "/" .. name, "rb")
    if not file then return end
    local data = file:read("a")
    file:close()
    return data
end
local function write(name, data)
    local file = assert(io.open(root .. "/" .. name, "wb"))
    assert(file:write(data))
    assert(file:close())
end
local function start(target)
    local query = assert(find.new(context, target))
    local request = assert(read("follow-find.request"))
    assert(request == read("follow-find.active"))
    local id, name = request:match("^id=([%w_-]+)\ntarget=([^\n]+)\n$")
    assert(id and #id <= 128 and name == target)
    -- 桥领取 .request 后只有 .active 保留授权。
    assert(os.remove(root .. "/follow-find.request"))
    return query, id, request
end
local function expect(query, wanted)
    local leg, reason = find.poll(context, query)
    assert(leg == nil and reason == wanted, tostring(reason) .. " ~= " .. wanted)
end
local function route(id, legs)
    return ('{"request_id":"%s","from":100000000,"goal":104000100,"legs":[%s]}'):format(id, legs)
end
local receipt = "status=route_ready\nfrom=100000000\ngoal=104000100\n"
local first = '{"map":100000000,"portal":"west00","x":-123,"y":0}'
local second = '{"map":104000000,"portal":"east00","x":321,"y":-50}'
local query, id, request = start("测试队友")
expect(query, "pending")
assert(not read("follow-find.request"), "等待时不能重新发布查询")
write("follow-find.result", "id=old\ntarget=测试队友\nstatus=same_map\n")
expect(query, "pending")
write("follow-find.result", "id=" .. id .. "\ntarget=Other\nstatus=same_map\n")
expect(query, "pending")
write("follow-find.active", (request:gsub("\n", "\r\n")))
write("route.follow.json", route(id, first .. "," .. second))
write("follow-find.result", ((request .. receipt):gsub("\n", "\r\n")))
local leg, reason = find.poll(context, query)
assert(not reason and leg.map_id == 100000000 and leg.target_map_id == 104000000 and leg.goal == 104000100)
assert(leg.portal == "west00" and leg.x == -123 and leg.y == 0)
assert(not read("follow-find.active"))
assert(not find.poll(context, query), "已交出的门户不应重复派发")

local direct, next_id, header = start("测试队友")
assert(next_id ~= id)
expect(direct, "pending")
write("route.follow.json", route(next_id, first) .. "\r\n")
write("follow-find.result", header .. receipt)
assert(assert(find.poll(context, direct)).target_map_id == 104000100)
for _, status in ipairs({"same_map", "different_channel", "timeout_or_offline", "no_route", "busy", "uncertain",
    "invalid", "send_failed", "itc", "cash_shop"}) do
    local current, _, data = start("Alice")
    write("follow-find.result", data .. "status=" .. status .. "\n")
    expect(current, status)
    assert(not read("follow-find.active"))
end

-- 同名旧回信、起点或最终图不符、门户串损坏，都不能启动移动。
for _, contents in ipairs({
    route("old", first), route("ID", first):gsub('"from":100000000', '"from":1'),
    route("ID", first):gsub('"goal":104000100', '"goal":2'), route("ID", second), route("ID", ""),
    route("ID", first .. "," .. first), route("ID", first .. ",{}"), route("ID", first):sub(1, -3),
    route("ID", first:gsub("west00", "")), route("ID", first:gsub("-123", "2147483648")),
}) do
    local current, token, data = start("Alice")
    write("route.follow.json", contents:gsub("ID", token))
    write("follow-find.result", data .. receipt)
    expect(current, "invalid_find_route")
end
for _, contents in ipairs({"status=pending\n", "status=same_map\nstatus=invalid\n", "status=route_ready\n",
    receipt:gsub("100000000", "1"), receipt:gsub("104000100", "0"), "status=route_ready\nfrom=1\ngoal=2\n"}) do
    local current, _, data = start("Alice")
    write("follow-find.result", data .. contents)
    expect(current, "invalid_find_response")
end

for _, change in ipairs({{world, "map_id", 101}, {world, "scene_generation", 8}, {world, "instance_id", "other"},
    {world, "ready", false}, {context.game.character, "id", 99}, {context.tick, "script_id", "new"}}) do
    local current, _, data = start("Alice")
    write("follow-find.result", data .. "status=same_map\n")
    local source, key, value = table.unpack(change)
    local previous = source[key]
    source[key] = value
    expect(current, "find_owner_changed")
    source[key] = previous
    assert(not read("follow-find.active"))
end
local old = assert(find.new(context, "Alice"))
-- Windows 上 rename 不能覆盖已有文件；在实际临时目录模拟该返回值。
local rename = os.rename
os.rename = function(source, destination)
    if read(destination:sub(#root + 2)) then return nil, "File exists" end
    return rename(source, destination)
end
local newer = assert(find.new(context, "Alice"))
os.rename = rename
local active = assert(read("follow-find.active"))
find.cancel(old)
find.cancel(old)
assert(read("follow-find.active") == active and read("follow-find.request") == active)
expect(old, "find_cancelled")
find.cancel(newer)
assert(not read("follow-find.active") and not read("follow-find.request"))
local stale = assert(find.new(context, "Alice"))
context.tick.time = context.tick.time + 10
expect(stale, "find_timeout")
assert(not read("follow-find.active") and not read("follow-find.request"))
for _, change in ipairs({{world, "map_id", 0}, {world, "scene_generation", 0}, {context.game.character, "id", 0},
    {context.tick, "script_id", ""}, {context.tick, "script_id", "invalid\n"}}) do
    local source, key, value = table.unpack(change)
    local previous = source[key]
    source[key] = value
    assert(select(2, find.new(context, "Alice")) == "find_identity_unavailable")
    source[key] = previous
end
os.rename = function(source, destination)
    if destination == root .. "/follow-find.request" then return nil, "Access denied" end
    return rename(source, destination)
end
assert(select(2, find.new(context, "Alice")) == "find_request_failed")
os.rename = rename
assert(not read("follow-find.active") and not read("follow-find.request.tmp"))
context.state.bot_root = root .. "/missing"
assert(select(2, find.new(context, "Alice")) == "find_request_failed")
print("find player: ok")
