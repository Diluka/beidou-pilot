-- One real manager and mailbox, no coordinator, no Web process or party.
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local root = assert(arg[1])
local function write(path, content)
    local file = assert(io.open(root .. "/" .. path, "wb"))
    assert(file:write(content))
    assert(file:close())
end
local function lines(path)
    local result = {}
    for line in io.lines(root .. "/" .. (path or "hunt.jsonl")) do result[#result + 1] = line end
    return result
end
local function contains(line, field)
    assert(line and line:find(field, 1, true), tostring(line) .. " lacks " .. field)
end
local manager = require("lib.agent.manager")
local sampling = require("lib.hunt.sampling")
local observations = require("lib.hunt.observations")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
local actor = {id = 10, job = 212, level = 160, hp = 500, max_hp = 500, mp = 90, max_mp = 100,
    party = {status = "none", generation = 1}, on_ground = true, x = 30, y = 100, skills = {}, experience = 100}
local world = {ready = true, map_id = 42, scene_generation = 3}
local session, facts = ("a"):rep(32), {}
local ctx = {
    tick = {script_id = session, time = 0, session_status = function() return {status = "running"} end},
    plugin_root = "bot", plugin_package_root = "bot", state = {bot_root = root},
    plugins = {start = function(id) return id end}, events = {publish = function() end},
    shared = {read = function(k) return facts[k] end, publish = function(k, v)
        facts[k] = {session_id = session, value = v}; return true
    end},
    game = {character = actor, world = world, scene = {monsters = {}, monsters_complete = true, players = {}}},
    scene = {terrain = {status = "available", navigation = nav, monster_spawns = {}}},
}
local settings = "target_job=212\nresident_rewards_enabled=0\nresident_condition_enabled=0\ncoordination=off\n"
write("config.conf", settings)
local state = manager.new()
local function tick(time, kind, id)
    ctx.tick.time = time
    if kind then write("queue/slot1.cmd", "id=" .. id .. "\nkind=" .. kind .. "\nsource=cli\nttl=0\n") end
    assert(manager.step(ctx, state))
end

tick(0)
assert(not io.open(root .. "/hunt.jsonl"))
write("hunt.jsonl", '{"torn"')
tick(1, "hunt", "first")
local run = session .. ":1"
assert(state.active_request.request_id == "first" and state.sampling.id == run)
tick(1.1)
local log = lines()
assert(#log == 2 and log[1] == '{"torn"')
contains(log[2], '"run":"' .. run .. '"')
contains(log[2], '"mode":"solo"')
contains(log[2], '"mobs":[]')
contains(log[2], '"platforms":[[1,0,100,100,0]')
local scheduler = state.sessions["agent:scheduler"].session_id
local goal = {request_id = "first", state = "active", goal_id = scheduler .. ":g1"}
facts["agent.goal.status"] = {session_id = scheduler, value = goal}
facts["agent.combat.directive"] = {session_id = scheduler, value = {request_id = "first", goal_id = goal.goal_id,
    map_id = 42, scene_generation = 3, version = 1, phase = "fight"}}
actor.experience = 140
tick(2)
contains(lines()[3], '"phase":"fight"')
contains(lines()[3], '"exp":140')
assert(not lines()[3]:find('"platforms"'))
world.ready = false
tick(2.4)
world.ready = true
tick(3)
contains(lines()[4], '"gap":true')
tick(3.1, "hunt", "second")
log = lines()
contains(log[5], '"end_reason":"superseded"')
contains(log[6], '"run":"' .. session .. ':2"')
contains(log[6], '"seq":1')
contains(log[6], '"phase":"unknown"')
assert(state.active_request.request_id == "second")

-- Sampling failures must not cancel Hunt or prevent real stop receipts being processed.
local capture = observations.capture
observations.capture = function() error("observation failure") end
tick(4.2)
observations.capture = capture
assert(state.active_request.request_id == "second" and #lines() == 6)
tick(5.3)
contains(lines()[7], '"gap":true')
local open = io.open
io.open = function(path, mode)
    if path == root .. "/hunt.jsonl" then return nil, "no space" end
    return open(path, mode)
end
tick(6.4)
assert(state.active_request.request_id == "second")
tick(6.6, "stop", "stop_test")
io.open = open
tick(7.8)
assert(not state.active_request and not state.sampling)
local receipt = assert(io.open(root .. "/queue/done/stop_test"))
assert(receipt:read("l") == "ok"); receipt:close()
local errors = 0
for _, line in ipairs(lines("events.jsonl")) do if line:find("hunt/sampling_error", 1, true) then errors = errors + 1 end end
assert(errors == 1)

tick(8, "hunt", "last")
facts["agent.goal.status"].value = {request_id = "last", state = "failed", reason = "executor_missing"}
tick(8.1)
contains(lines()[9], '"end_reason":"executor_missing"')
assert(not state.sampling)
tick(9, "hunt", "returning")
world.scene_generation = 4
tick(9.1)
contains(lines()[11], '"end_reason":"map_changed"')
assert(not state.sampling)

-- Role preferences, recovery with the same request ID, and bounded rotation.
write("config.conf", settings .. "metrics_enabled=0\n")
local isolated = manager.new()
local request = {kind = "hunt", request_id = "carried", character_id = 10, map_id = 42, scene_generation = 4}
isolated.active_request = request
world.character = actor
sampling.step(ctx, isolated, world)
assert(not isolated.sampling and #lines() == 11)
write("config.conf", settings)
ctx.tick.script_id = ("b"):rep(32)
local resumed = manager.new()
resumed.active_request = request
sampling.step(ctx, resumed, world)
assert(resumed.sampling and resumed.sampling.id ~= run)
sampling.step(ctx, resumed, world, true, "reward_handoff")
contains(lines()[13], '"end_reason":"reward_handoff"')
write("hunt.jsonl", (" "):rep(2 * 1024 * 1024 - 8))
sampling.step(ctx, resumed, world)
assert(#lines() == 1)
assert(#lines("hunt.1.jsonl")[1] == 2 * 1024 * 1024 - 8)
local current = resumed.sampling.id
write("config.conf", settings .. "manage_metrics=0\n")
sampling.step(ctx, resumed, world)
assert(not resumed.sampling and #lines() == 1)
write("config.conf", settings .. "manage_metrics=1\n")
sampling.step(ctx, resumed, world)
assert(resumed.sampling.id ~= current and #lines() == 2)
print("solo Hunt sampling lifecycle: ok")
