-- Explicit/automatic supply now opens a host preflight handshake instead of retiring on the
-- trigger tick: publish supply/low, then wait for <bot_root>/supply/decision.<request_id>.
-- Only "ok" (with a locally validated retreat route) or the validated 30s local fallback may
-- start a retreat; predictable failures keep the current plan running.
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local io_module, supply, travel, sustain, idle = require("lib.io"), require("lib.supply"),
    require("lib.travel"), require("lib.sustain"), require("lib.idle")
local world_module = require("lib.world")
local old_open, old_poll, old_publish, old_event = io.open, io_module.poll, io_module.publish, io_module.event
local old_check, old_load, old_retreat_start = supply.check, travel.load_route, travel.retreat_start
local old_new, old_step, old_sustain, old_idle = travel.new, travel.step, sustain.step, idle.step
local old_observe = world_module.observe

local fixture = dofile("bot/test/fixtures/synthetic.lua")
local events, commands, stops, sustains = {}, {}, 0, 0
local plan = ""
local decisions = {}
local check_result = {status = "low", reason = "low", items = {{kind = "red", item_id = 2000000, quantity = 1, threshold = 5}}}
local retreat_route = {{map = 2, portal = "out00", x = 50, y = 100}}
local retreat_goal = 1
local step_status, step_reason = "running", nil
local generation = 0

local function copy(value)
    local result = {}
    for key, item in pairs(value) do result[key] = item end
    return result
end

io.open = function(path, mode)
    if path == "/pre/plan.conf" then
        return {read = function() return plan end, close = function() end}
    end
    local request_id = path:match("^/pre/supply/decision%.([%w_%-]+)$")
    if request_id then
        local content = decisions[request_id]
        if not content then return nil end
        decisions[request_id] = nil
        return {read = function() return content end, close = function() end}
    end
    return old_open(path, mode)
end
io_module.poll = function() local current = commands; commands = {}; return current end
io_module.publish = function() return true end
io_module.event = function(_, kind, data) events[#events + 1] = {kind = kind, data = data}; return true end
supply.check = function(_, inventory)
    if inventory == nil then return {status = "error", reason = "inventory_unavailable"} end
    return copy(check_result)
end
travel.load_route = function(path)
    assert(type(path) == "string")
    if path:match("retreat") then
        if not retreat_route then return nil end
        return retreat_route, retreat_goal
    end
    return {{map = 1}}, 2
end
travel.retreat_start = old_retreat_start
travel.new = function(legs, goal) return {legs = legs, goal = goal, index = 1} end
travel.step = function() return step_status, step_reason end
sustain.step = function() sustains = sustains + 1; return false end
idle.step = function() return "waiting", "safe_platform" end

local function new_context(mode, options)
    options = options or {}
    generation = generation + 1
    local player = {
        status = function() return {busy = false, blocked_reason = nil, held = {},
            slots = {item = {}, transaction = {}}} end,
        stop = function() stops = stops + 1; return true end,
        move = function() end, jump = function() end, pickup = function() end,
        skill = function() end, use_item = function() end, attack = function() end,
    }
    local ctx = {
        tick = {time = 0, script_id = "precheck"},
        state = {bot_root = "/pre", bot = {mode = mode, config = {
            metrics_enabled = 0,
            resident_equipment_enabled = 0,
            resident_ap_enabled = 0,
            resident_sp_enabled = 0,
        }, player = player}},
        scene = {terrain = {status = options.terrain_available and "available" or "unavailable",
            navigation = options.terrain_available and fixture.navigation or nil}},
        game = {
            character = {x = 50, y = 100, on_ground = true, action_idle = true,
                hp = 100, max_hp = 100, mp = 100, max_mp = 100},
            world = {ready = true, map_id = options.map_id or 2, scene_generation = generation},
            scene = {},
            inventory = {status = options.inventory_status or "ok", items = {}},
            player = player,
        },
    }
    ctx.state.bot.player = player
    return ctx
end

local function find(kind, result)
    for i = #events, 1, -1 do
        if events[i].kind == kind and (result == nil or events[i].data and events[i].data.result == result) then
            return events[i].data
        end
    end
end

local function has(kind)
    for _, event in ipairs(events) do if event.kind == kind then return true end end
    return false
end

local file = assert(old_open("bot/main.lua"))
local tick_main = assert(load(file:read("*a") .. "\nreturn main"))()
file:close()

local function tick(ctx, time)
    ctx.tick.time = time
    return tick_main(ctx)
end

-- 1) Explicit supply command with a real low reading waits for the host and then retreats.
local ctx = new_context("follow", {terrain_available = true})
plan = "safe_map=1\nretreat_route=/pre/route.retreat.json\n"
check_result = {status = "low", reason = "low", items = {{kind = "red", item_id = 2000000, quantity = 1, threshold = 5}}}
decisions, events = {}, {}
commands = {{id = "supply-1", kind = "supply", _ok = true}}
assert(tick(ctx, 0) == nil)
local low = find("supply/low")
assert(low and low.request_id == "supply-1" and low.session_id == "precheck" and low.map_id == 2,
    "explicit supply must publish the confirmed low reading with its request id")
assert(ctx.state.supply_precheck and ctx.state.supply_precheck.request_id == "supply-1"
    and ctx.state.supply_precheck.source == "command", "explicit supply must wait for the host decision")
assert(ctx.state.bot.mode == "follow" and not ctx.state.supply_retreat and not ctx.state.travel,
    "opening a precheck must not retreat or plan a route")
assert(stops > 0 and not has("supply/retreat") and not has("supply/command"),
    "precheck opening only holds input and publishes supply/low")
local waiting_events, waiting_sustains = #events, sustains
assert(tick(ctx, 0.5) == nil and #events == waiting_events and ctx.state.supply_precheck,
    "a pending precheck must only hold the input while it waits")
assert(sustains == waiting_sustains + 1, "a pending precheck must keep sustaining the character")
decisions["supply-1"] = "ok"
assert(tick(ctx, 1) == nil)
local retreat_command = find("supply/command", "retreat")
assert(retreat_command and retreat_command.request_id == "supply-1",
    "an approved decision must answer the original supply command with result=retreat")
local started = find("supply/retreat", "started")
assert(started and started.request_id == "supply-1" and started.goal == 1,
    "an approved decision must begin the locally validated retreat")
assert(ctx.state.bot.mode == "retreat" and ctx.state.supply_retreat
    and ctx.state.supply_retreat.source == "command" and ctx.state.travel,
    "retreat must own the session after an approved decision")

-- 2) A rejected decision answers the command with an error and keeps the current plan.
ctx = new_context("follow")
plan = ""
decisions, events = {}, {}
commands = {{id = "supply-reject", kind = "supply", _ok = true}}
assert(tick(ctx, 0) == nil)
assert(find("supply/low").request_id == "supply-reject" and ctx.state.supply_precheck)
decisions["supply-reject"] = "reject=no_supported_shop"
assert(tick(ctx, 1) == nil)
local rejected = find("supply/command", "error")
assert(rejected and rejected.reason == "no_supported_shop" and rejected.request_id == "supply-reject",
    "a rejected decision must answer the supply command with its concrete reason")
assert(ctx.state.bot.mode == "follow" and not ctx.state.supply_retreat and not ctx.state.supply_precheck
    and not has("supply/retreat"), "a rejected decision must not retreat or enter supply_hold")

-- 3) Predictable supply failures never retire; they answer the explicit command directly.
local failures = {
    {name = "invalid_config", check = {status = "error", reason = "invalid_config"}},
    {name = "not_configured", check = {status = "not_configured", reason = "not_configured"}},
    {name = "inventory_unavailable", inventory = "unavailable"},
}
for index, failure in ipairs(failures) do
    check_result = failure.check or {status = "low", reason = "low", items = {}}
    ctx = new_context("idle", {inventory_status = failure.inventory})
    plan = ""
    decisions, events = {}, {}
    local request_id = "supply-fail-" .. index
    commands = {{id = request_id, kind = "supply", _ok = true}}
    assert(tick(ctx, 0) == nil)
    local error_event = find("supply/command", "error")
    assert(error_event and error_event.reason == failure.name and error_event.request_id == request_id,
        failure.name .. " must answer the explicit supply command with its concrete reason")
    assert(not ctx.state.supply_retreat and not ctx.state.supply_precheck and ctx.state.bot.mode == "idle",
        failure.name .. " must keep the mode and never enter supply_hold")
    assert(not has("supply/retreat"), failure.name .. " must not start a retreat")
end

-- 4) The 30s local fallback retreats only when the local retreat route is fully validated.
check_result = {status = "low", reason = "low", items = {{kind = "red", item_id = 2000000, quantity = 0, threshold = 5}}}
ctx = new_context("idle", {terrain_available = true})
plan = "safe_map=1\n"
decisions, events = {}, {}
commands = {{id = "supply-fallback", kind = "supply", _ok = true}}
assert(tick(ctx, 0) == nil and ctx.state.supply_precheck)
assert(tick(ctx, 30) == nil)
local fallback = find("supply/precheck", "fallback")
assert(fallback and fallback.request_id == "supply-fallback",
    "an unanswered precheck must publish the local fallback decision")
local fallback_command = find("supply/command", "retreat")
assert(fallback_command and fallback_command.request_id == "supply-fallback",
    "the validated local fallback must answer the original supply command")
assert(ctx.state.bot.mode == "retreat" and ctx.state.supply_retreat and ctx.state.travel,
    "the validated local fallback must begin the retreat")

-- 5) The 30s local fallback without a usable retreat keeps the plan and reports why.
check_result = {status = "low", reason = "low", items = {}}
ctx = new_context("idle")
plan = "retreat_route=/pre/missing.retreat.json\n"
retreat_route = nil
decisions, events = {}, {}
commands = {{id = "supply-no-route", kind = "supply", _ok = true}}
assert(tick(ctx, 0) == nil and ctx.state.supply_precheck)
assert(tick(ctx, 30) == nil)
local no_route = find("supply/command", "error")
assert(no_route and no_route.reason == "safe_map_unavailable" and no_route.request_id == "supply-no-route",
    "a timeout without a validated route must report safe_map_unavailable")
assert(ctx.state.bot.mode == "idle" and not ctx.state.supply_retreat and not ctx.state.supply_precheck
    and not has("supply/retreat"), "a failed local fallback must not retreat or enter supply_hold")
retreat_route = {{map = 2, portal = "out00", x = 50, y = 100}}

-- 6) Hunt-mode automatic low water trigger waits for the host decision before retreating.
check_result = {status = "low", reason = "low", items = {{kind = "red", item_id = 2000000, quantity = 2, threshold = 5}}}
ctx = new_context("hunt", {terrain_available = true})
plan = "safe_map=1\n"
decisions, events = {}, {}
assert(tick(ctx, 0) == nil)
local auto_low = find("supply/low")
assert(auto_low and auto_low.request_id and auto_low.request_id:match("^auto%-precheck%-%d+$"),
    "automatic low water must publish a supply/low carrying a request id")
assert(ctx.state.bot.mode == "hunt" and not ctx.state.supply_retreat and ctx.state.supply_precheck,
    "automatic low water must wait for the host instead of retreating on the trigger tick")
assert(stops > 0, "the precheck wait must hold the movement input")
decisions[ctx.state.supply_precheck.request_id] = "ok"
assert(tick(ctx, 1) == nil)
assert(ctx.state.bot.mode == "retreat" and ctx.state.supply_retreat
    and ctx.state.supply_retreat.source == "auto", "an approved automatic low water must retreat")
local auto_started = find("supply/retreat", "started")
assert(auto_started and auto_started.request_id == auto_low.request_id,
    "the automatic retreat must carry the precheck request id")
assert(not has("supply/command"), "automatic prechecks do not answer an explicit supply command")

-- 7) A failed retreat resumes the previous plan once the supplies are proven full again.
check_result = {status = "low", reason = "low", items = {{kind = "red", item_id = 2000000, quantity = 2, threshold = 5}}}
ctx = new_context("hunt", {terrain_available = true})
plan = "safe_map=1\n"
decisions, events = {}, {}
assert(tick(ctx, 0) == nil)
decisions[ctx.state.supply_precheck.request_id] = "ok"
assert(tick(ctx, 1) == nil and ctx.state.supply_retreat)
step_status, step_reason = "failed", "blocked"
assert(tick(ctx, 2) == nil)
assert(ctx.state.bot.mode == "supply_hold" and ctx.state.supply_retreat.failed == "blocked",
    "a failed retreat must shelter in supply_hold")
assert(find("supply/retreat", "failed").reason == "blocked")
step_status, step_reason = "running", nil
check_result = {status = "full", reason = "full"}
assert(tick(ctx, 3) == nil)
local recovered = find("supply/recover_auto")
assert(recovered and recovered.mode == "hunt", "proven full supplies must publish supply/recover_auto")
assert(ctx.state.bot.mode == "hunt" and not ctx.state.supply_retreat,
    "proven full supplies must restore the previous plan automatically")

-- 8) A pending precheck protects the session from hunt/follow commands.
check_result = {status = "low", reason = "low", items = {}}
ctx = new_context("hunt")
plan = ""
decisions, events = {}, {}
assert(tick(ctx, 0) == nil and ctx.state.supply_precheck)
commands = {
    {id = "hunt-during-precheck", kind = "hunt", _ok = true},
    {id = "follow-during-precheck", kind = "follow", target = "owner", _ok = true},
}
assert(tick(ctx, 1) == nil)
local protected = 0
for _, event in ipairs(events) do
    if event.kind == "command/hunt" or event.kind == "command/follow" then
        assert(event.data.reason == "supply_protected", "pending prechecks must protect hunt/follow")
        protected = protected + 1
    end
end
assert(protected == 2, "both hunt and follow commands must be rejected while the precheck waits")
assert(ctx.state.bot.mode == "hunt" and not ctx.state.supply_retreat)

-- 8b) stop/stay cancels a pending precheck instead of letting a late fallback retreat.
check_result = {status = "low", reason = "low", items = {}}
ctx = new_context("hunt")
plan = ""
decisions, events = {}, {}
commands = {{id = "supply-stop-precheck", kind = "supply", _ok = true}}
assert(tick(ctx, 0) == nil and ctx.state.supply_precheck)
commands = {{id = "stop-during-precheck", kind = "stop", _ok = true}}
assert(tick(ctx, 1) == nil and not ctx.state.supply_precheck and not ctx.state.supply_retreat)
local stopped_reply = find("supply/command")
assert(stopped_reply and stopped_reply.reason == "operator_stopped"
    and stopped_reply.request_id == "supply-stop-precheck",
    "stop must answer and cancel the pending supply request")
assert(tick(ctx, 40) == nil and not ctx.state.supply_retreat and not has("supply/retreat"),
    "a cancelled precheck must not fall back into a retreat later")

-- 9) A rejected idle map-binding precheck backs off for 60s before requesting again.
check_result = {status = "low", reason = "low", items = {{kind = "red", item_id = 2000000, quantity = 0, threshold = 5}}}
ctx = new_context("idle")
plan = "hunt_map=2\nsafe_map=1\n"
decisions, events = {}, {}
assert(tick(ctx, 0) == nil and ctx.state.supply_precheck
    and ctx.state.supply_precheck.source == "map_binding")
local map_binding_lows = 0
for _, event in ipairs(events) do if event.kind == "supply/low" then map_binding_lows = map_binding_lows + 1 end end
assert(map_binding_lows == 1, "the dangerous-map trigger publishes one low fact carrying its request id")
local rejected_request = ctx.state.supply_precheck.request_id
decisions[rejected_request] = "reject=no_supported_shop"
assert(tick(ctx, 1) == nil)
local rejected_error = find("supply/error")
assert(rejected_error and rejected_error.reason == "no_supported_shop" and rejected_error.request_id == rejected_request,
    "automatic precheck rejection must publish supply/error with the concrete reason")
assert(ctx.state.bot.mode == "idle" and not ctx.state.supply_retreat and not ctx.state.supply_precheck)
local low_events = #events
assert(tick(ctx, 2) == nil and #events == low_events,
    "the 60s retry backoff must not re-request the precheck")
assert(tick(ctx, 61) == nil and ctx.state.supply_precheck
    and ctx.state.supply_precheck.source == "map_binding",
    "the automatic trigger must request again after the backoff window")

-- 9b) The world observation branch fails a stalled precheck with its concrete reason.
check_result = {status = "low", reason = "low", items = {}}
ctx = new_context("follow")
plan = ""
decisions, events = {}, {}
commands = {{id = "supply-world-lost", kind = "supply", _ok = true}}
assert(tick(ctx, 0) == nil and ctx.state.supply_precheck)
world_module.observe = function() return nil, "guard_unavailable" end
assert(tick(ctx, 30) == nil)
local stalled = find("supply/error")
assert(stalled and stalled.reason == "world_unavailable" and stalled.request_id == "supply-world-lost",
    "a precheck that times out without world observations must report world_unavailable")
assert(not ctx.state.supply_precheck and not ctx.state.supply_retreat and not has("supply/retreat"))
world_module.observe = old_observe

-- 9c) A retreat that loses world observations for 10s fails into supply_hold.
check_result = {status = "low", reason = "low", items = {}}
ctx = new_context("hunt", {terrain_available = true})
plan = "safe_map=1\n"
decisions, events = {}, {}
assert(tick(ctx, 0) == nil and ctx.state.supply_precheck)
decisions[ctx.state.supply_precheck.request_id] = "ok"
assert(tick(ctx, 1) == nil and ctx.state.supply_retreat)
world_module.observe = function() return nil, "guard_unavailable" end
assert(tick(ctx, 2) == nil and ctx.state.supply_retreat.status == "waiting_observation")
assert(tick(ctx, 12) == nil)
local lost = find("supply/retreat", "failed")
assert(lost and lost.reason == "world_unavailable" and ctx.state.bot.mode == "supply_hold",
    "a retreat without world observations for 10s must fail into supply_hold")
world_module.observe = old_observe

-- 10) Death while retreating reports the lost retreat and clears the supply state.
check_result = {status = "low", reason = "low", items = {{kind = "red", item_id = 2000000, quantity = 0, threshold = 5}}}
ctx = new_context("hunt", {terrain_available = true})
plan = "safe_map=1\n"
decisions, events = {}, {}
assert(tick(ctx, 0) == nil and ctx.state.supply_precheck)
decisions[ctx.state.supply_precheck.request_id] = "ok"
assert(tick(ctx, 1) == nil and ctx.state.supply_retreat and ctx.state.bot.mode == "retreat")
local death_request_id = ctx.state.supply_retreat.request_id
ctx.game.character.hp = 0
assert(tick(ctx, 2) == nil)
local death = find("supply/retreat", "failed")
assert(death and death.reason == "character_dead" and death.request_id == death_request_id
    and not ctx.state.supply_retreat, "death during a retreat must report character_dead and clear it")
assert(ctx.state.bot.mode == "dead" and not ctx.state.supply_precheck)

io.open, io_module.poll, io_module.publish, io_module.event = old_open, old_poll, old_publish, old_event
supply.check, travel.load_route, travel.retreat_start = old_check, old_load, old_retreat_start
travel.new, travel.step, sustain.step, idle.step = old_new, old_step, old_sustain, old_idle
world_module.observe = old_observe
print("supply precheck tests passed")
