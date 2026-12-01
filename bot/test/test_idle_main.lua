package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local io_module = require("lib.io")
local idle = require("lib.idle")
local follow_crossmap = require("lib.follow_crossmap")
local terrain = require("lib.terrain")
local saved_poll, saved_publish, saved_event = io_module.poll, io_module.publish, io_module.event
local saved_idle, saved_crossmap, saved_game = idle.step, follow_crossmap.step, game
local events, commands, moves, idle_calls = {}, {}, {}, 0
io_module.poll = function()
    local current = commands
    commands = {}
    return current
end
io_module.publish = function() return true end
io_module.event = function(_, kind, data)
    events[#events + 1] = { kind = kind, data = data }
    return true
end
follow_crossmap.step = function() return false end
idle.step = function()
    idle_calls = idle_calls + 1
    return "waiting", "test"
end

local fixture = dofile("bot/test/fixtures/synthetic.lua")
local graph = assert(terrain.build(fixture.navigation))
local player = {
    status = function() return {slots = {item = {}}, held = {}} end,
    move = function(direction)
        moves[#moves + 1] = direction or "stop"
        return true
    end,
    skill = function(skill_id)
        moves[#moves + 1] = skill_id and "skill" or "skill_stop"
        return true
    end,
    use_item = function(item_id)
        moves[#moves + 1] = item_id == nil and "item_stop" or "item"
        return true
    end,
    pickup = function(held)
        moves[#moves + 1] = held == false and "pickup_stop" or "pickup"
        return true
    end,
    jump = function(held)
        moves[#moves + 1] = held == false and "jump_stop" or "jump"
        return true
    end,
    attack = function(held)
        moves[#moves + 1] = held == false and "attack_stop" or "attack"
        return true
    end,
    equip = function()
        moves[#moves + 1] = "equip"
        return true
    end,
    stop = function()
        moves[#moves + 1] = "player_stop"
        return true
    end,
    revive = function() return true end,
}
local ctx = {
    tick = { time = 0, index = 1, script_id = "idle-main" },
    state = {
        bot_root = "/idle-main",
        started_at = 0,
        last_poll = nil,
        graph = graph,
        graph_generation = 1,
        bot = {
            mode = "idle",
            player = player,
            config = {
                metrics_enabled = 0,
                resident_ap_enabled = 0,
                resident_sp_enabled = 0,
                hp_item = 0,
                mp_item = 0,
            },
        },
    },
    scene = { terrain = { status = "available", navigation = fixture.navigation } },
    game = {
        player = player,
        character = {
            x = 20,
            y = 100,
            on_ground = true,
            action_idle = true,
            hp = 100,
            max_hp = 100,
            mp = 100,
            max_mp = 100,
        },
        world = { ready = true, map_id = fixture.map_id, scene_generation = 1 },
        scene = {
            players = {},
            monsters = { { object_id = 7, template_id = 100, x = 30, y = 100, active = true } },
            drops = {},
        },
        inventory = { status = "ok", items = {} },
    },
}
game = ctx.game
local file = assert(io.open("bot/main.lua"))
local tick = assert(load(file:read("*a") .. "\nreturn main", "bot/main.lua"))()
file:close()
local dependencies = {}
for index = 1, math.huge do
    local name, value = debug.getupvalue(tick, index)
    if name == nil then break end
    dependencies[name] = value
end
local resident_module, combat_module = assert(dependencies.resident), assert(dependencies.combat)
local saved_resident = resident_module.step
tick(ctx)
assert(idle_calls == 1, "main must route terrain-ready idle ticks through the defense controller")

ctx.state.idle_guard = {
    scope = tostring(fixture.map_id) .. ":1",
    refuge = {
        kind = "rope",
        rope = 1,
        exit_platform = 3,
        exit_y = 120,
        x = 260,
        y = 140,
    },
}
ctx.state.mover = { status = "done", on_rope = true, rope_index = 1 }
ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = 260, 140, false
ctx.tick.time, ctx.tick.index = 1, 2
ctx.state.last_poll = nil
commands = { { id = "follow", kind = "follow", target = "Owner", source = "test", _ok = true } }
tick(ctx)
assert(
    ctx.state.bot.mode == "follow"
        and ctx.state.idle_rope_exit
        and ctx.state.idle_rope_exit.exit_platform == 3
        and ctx.state.idle_guard == nil
        and moves[#moves] == "up",
    "leaving idle rope refuge must climb to the verified top platform before follow"
)

ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = 220, 120, true
ctx.tick.time, ctx.tick.index = 2, 3
ctx.state.last_poll = nil
tick(ctx)
assert(ctx.state.idle_rope_exit == nil, "landing after rope refuge must release the pending mode transition")
local left = false
for _, event in ipairs(events) do
    if event.kind == "idle/refuge" and event.data.result == "left_rope" then left = true end
end
assert(left, "rope exit must publish a confirmed landing event")

ctx.state.idle_rope_exit =
    { started = 2, map_id = fixture.map_id, scene_generation = 1, rope = 1, exit_platform = 3, exit_y = 120 }
ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = 280, 160, true
ctx.tick.time, ctx.tick.index = 3, 4
ctx.state.last_poll = nil
tick(ctx)
local fallback = false
for _, event in ipairs(events) do
    if event.kind == "idle/refuge" and event.data.result == "left_rope_fallback" and event.data.platform == 4 then
        fallback = true
    end
end
assert(
    fallback and ctx.state.idle_rope_exit == nil,
    "a knock-off landing must be reported as a fallback platform instead of the verified rope top"
)

ctx.state.bot.mode, ctx.state.bot.target = "follow", "Owner"
ctx.state.idle_guard = {
    scope = tostring(fixture.map_id) .. ":1",
    refuge = {
        kind = "rope",
        rope = 1,
        exit_platform = 3,
        exit_y = 120,
        x = 260,
        y = 140,
    },
    ignored = {},
    failed = {},
    next_scan = math.huge,
}
ctx.state.idle_rope_exit = {
    started = 4,
    map_id = fixture.map_id,
    scene_generation = 1,
    rope = 1,
    exit_platform = 3,
    exit_y = 120,
    reason = "rope_threatened",
}
ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = 260, 140, false
ctx.tick.time, ctx.tick.index = 4, 5
ctx.state.last_poll = nil
commands = { { id = "stop", kind = "stop", source = "test", _ok = true } }
tick(ctx)
assert(
    ctx.state.bot.mode == "idle" and ctx.state.idle_rope_exit == nil and moves[#moves] ~= "up",
    "stop must cancel a pending rope exit instead of resubmitting upward movement: mode="
        .. tostring(ctx.state.bot.mode)
        .. " pending="
        .. tostring(ctx.state.idle_rope_exit ~= nil)
        .. " move="
        .. tostring(moves[#moves])
)

ctx.state.bot.mode, ctx.state.bot.target = "follow", "Owner"
ctx.state.idle_rope_exit =
    { started = 4, map_id = fixture.map_id, scene_generation = 1, rope = 1, exit_platform = 3, exit_y = 120 }
ctx.game.character.on_ground = false
ctx.tick.time, ctx.tick.index = 13, 6
ctx.state.last_poll = nil
tick(ctx)
assert(
    ctx.state.bot.mode == "idle"
        and ctx.state.bot.target == nil
        and ctx.state.idle_rope_exit == nil
        and ctx.state.bot.last_error == "idle_rope_exit_timeout"
        and ctx.state.travel_suspended == true
        and ctx.state.travel == nil,
    "rope exit timeout must fall back to protected idle instead of starting the requested mode in the air"
)

ctx.state.bot.mode, ctx.state.bot.target = "idle", nil
ctx.state.mover = { status = "done" }
ctx.game.world.facing = "Right"
ctx.game.character.x, ctx.game.character.y, ctx.game.character.on_ground = 20, 100, true
local defensive_world = {
    map_id = fixture.map_id,
    scene_generation = 1,
    now = 14,
    character = { x = 20, y = 100, platform = 1, on_ground = true, mp = 100 },
    mobs = { { object_id = 7, template_id = 100, x = 30, y = 100, platform = 1, active = true } },
    owner = { present = false },
}
assert(
    combat_module.step(ctx, defensive_world, defensive_world.mobs[1], ctx.state.mover, { defensive = true })
        == "running"
)
assert(ctx.state.combat ~= nil)
ctx.state.idle_guard = {
    scope = tostring(fixture.map_id) .. ":1",
    action = "combat",
    target = 7,
    combat_platform = 1,
    ignored = {},
    failed = {},
    next_scan = 14,
}
resident_module.step = function() return { module = "sustain", status = "running", block_dynamic = true } end
ctx.tick.time, ctx.tick.index = 14, 7
ctx.state.last_poll = nil
tick(ctx)
assert(
    ctx.state.combat == nil and ctx.state.idle_guard == nil and moves[#moves] == "skill_stop",
    "resident takeover without a new action must release idle defensive combat"
)

ctx.state.mover = {status = "done"}
ctx.state.travel = {}
defensive_world.now = 15
assert(
    combat_module.step(ctx, defensive_world, defensive_world.mobs[1], ctx.state.mover, {defensive = true})
        == "running"
)
ctx.state.idle_guard = {
    scope = tostring(fixture.map_id) .. ":1",
    action = "combat",
    target = 7,
    combat_platform = 1,
    ignored = {},
    failed = {},
    next_scan = 15,
}
local first_new_action = #moves + 1
resident_module.step = function(context)
    context.game.player.equip("test-ref", -11)
    return {module = "equipment", status = "claiming", block_dynamic = true,
        action_owned = true}
end
ctx.tick.time, ctx.tick.index = 15, 8
ctx.state.last_poll = nil
local observed_x, observed_y = ctx.game.character.x, ctx.game.character.y
ctx.game.character.x, ctx.game.character.y = nil, nil
tick(ctx)
ctx.game.character.x, ctx.game.character.y = observed_x, observed_y
local saw_equip, overwritten = false, false
for index = first_new_action, #moves do
    if moves[index] == "equip" then saw_equip = true end
    if saw_equip and moves[index] == "player_stop" then overwritten = true end
end
assert(ctx.state.combat == nil and ctx.state.idle_guard == nil and saw_equip and not overwritten,
    "idle cleanup must preserve a resident one-shot action submitted in the same tick")

ctx.state.mover = {status = "running", jump_held = true}
ctx.state.idle_guard = {
    scope = tostring(fixture.map_id) .. ":1",
    action = "refuge",
    refuge = {kind = "platform", platform = 1},
}
ctx.game.player.skill(1)
local first_release = #moves + 1
resident_module.step = function()
    return {module = "sustain", status = "claiming", block_dynamic = true,
        action_owned = false}
end
ctx.tick.time, ctx.tick.index = 16, 9
ctx.state.last_poll = nil
tick(ctx)
local released = false
for index = first_release, #moves do
    if moves[index] == "skill_stop" then released = true end
end
assert(ctx.state.mover == nil and ctx.state.idle_guard == nil and released,
    "resident takeover without a new action must release a discarded refuge mover action")

ctx.state.equipment_takeover_active = nil
local suspended_travel = {index = 2, graph = {}, mover = {}, path = {}, portal_wait = 17,
    rope_portal = {index = 9}, rope_portal_armed = true}
ctx.state.travel = suspended_travel
resident_module.step = function()
    return {module = "equipment", status = "claiming", block_dynamic = true,
        action_owned = false, movement_owned = false}
end
ctx.tick.time, ctx.tick.index = 17, 10
ctx.state.last_poll = nil
tick(ctx)
assert(ctx.state.equipment_takeover_active == true)
assert(ctx.state.travel == suspended_travel and suspended_travel.index == 2
    and suspended_travel.graph == nil and suspended_travel.mover == nil and suspended_travel.path == nil
    and suspended_travel.portal_wait == 17 and suspended_travel.rope_portal.index == 9
    and suspended_travel.rope_portal_armed == true and suspended_travel.suspended_at == 17,
    "equipment takeover must suspend a route without losing its leg or pending portal confirmation")
ctx.state.equipment_runtime = {mover = {status = "running", jump_held = true}, stable = {count = 1}}
resident_module.step = function()
    return {module = "sustain", status = "claiming", block_dynamic = true,
        action_owned = false, movement_owned = false}
end
ctx.tick.time, ctx.tick.index = 18, 11
ctx.state.last_poll = nil
tick(ctx)
assert(ctx.state.equipment_takeover_active == nil and ctx.state.equipment_runtime.mover == nil
    and ctx.state.equipment_runtime.stable == nil,
    "higher-priority resident work must discard interrupted equipment movement state")
resident_module.step = function()
    return {module = "equipment", status = "claiming", block_dynamic = true,
        action_owned = false, movement_owned = false}
end
ctx.tick.time, ctx.tick.index = 19, 12
ctx.state.last_poll = nil
tick(ctx)
assert(ctx.state.equipment_takeover_active == true,
    "equipment must re-establish takeover before resuming safe movement")
local first_safe_move = #moves + 1
resident_module.step = function(context)
    context.game.player.move("right")
    context.game.player.jump()
    return {module = "equipment", status = "claiming", block_dynamic = true,
        action_owned = true, movement_owned = true}
end
ctx.tick.time, ctx.tick.index = 20, 13
ctx.state.last_poll = nil
tick(ctx)
local saw_right, saw_jump, movement_overwritten, action_overwritten = false, false, false, false
for index = first_safe_move, #moves do
    if moves[index] == "right" then saw_right = true end
    if moves[index] == "jump" then saw_jump = true end
    if saw_right and moves[index] == "stop" then movement_overwritten = true end
    if saw_jump and moves[index] == "jump_stop" then action_overwritten = true end
end
assert(saw_right and saw_jump and not movement_overwritten and not action_overwritten,
    "equipment safe movement must retain both resident input channels after main cleanup")
ctx.state.travel = nil
resident_module.step = function()
    return {module = "equipment", status = "idle", block_dynamic = false}
end
ctx.tick.time, ctx.tick.index = 21, 14
ctx.state.last_poll = nil
tick(ctx)
assert(ctx.state.equipment_takeover_active == nil,
    "equipment takeover ownership must clear after every resident module releases")

resident_module.step = saved_resident
ctx.state.bot.mode, ctx.state.bot.target = "idle", nil
ctx.state.graph, ctx.state.graph_generation = graph, 1
ctx.state.last_poll = nil
ctx.game.world.scene_generation = 2
ctx.tick.time, ctx.tick.index = 15, 8
local idle_before_rebuild = idle_calls
tick(ctx)
assert(
    idle_calls == idle_before_rebuild and ctx.state.graph_generation == 2,
    "scene transitions must rebuild terrain without running refuge search in the same tick"
)
ctx.state.last_poll = nil
ctx.tick.time, ctx.tick.index = 16, 9
tick(ctx)
assert(
    idle_calls == idle_before_rebuild + 1,
    "idle refuge search must resume on the tick after terrain reconstruction"
)

local revive_calls, revive_status = 0, {}
player.revive = function()
    revive_calls = revive_calls + 1
    return true
end
player.status = function() return {slots = {transaction = revive_status}} end
-- The native bridge can project character IDs as integral Lua floats (7.0).
ctx.game.character.id, ctx.game.character.hp = 7.0, 0
ctx.state.bot.mode = "hunt"
local function death_tick(at, ...)
    commands = {...}
    ctx.state.last_poll = nil
    ctx.tick.time = at
    ctx.tick.index = ctx.tick.index + 1
    tick(ctx)
end
local function request(id, kind)
    return {id = id, kind = kind, _ok = true}
end
local function receipt(id)
    for _, command in ipairs(ctx.state.pending_receipts) do
        if command.id == id then return command end
    end
end
death_tick(22, request("status-on-death", "status"))
assert(ctx.state.bot.mode == "dead" and revive_calls == 0 and receipt("status-on-death")._ok)
assert(moves[#moves] == "player_stop", "death must release old inputs")
death_tick(23, request("hunt-no-dialog", "hunt"))
assert(revive_calls == 0 and receipt("hunt-no-dialog") == nil)
death_tick(23.1)
assert(revive_calls == 1)
-- A previous action's sticky dispatched flag does not prove a revive click.
revive_status = {reason = "revive_dialog_unavailable", dispatched = true, effect = "rejected",
    feedback_session_id = ctx.tick.script_id}
death_tick(26.1)
assert(receipt("hunt-no-dialog")._reason == "revive_dialog_unavailable")
assert(ctx.state.bot.mode == "dead")
death_tick(27, request("supply-after-death", "supply"))
death_tick(27.1)
revive_status = {reason = "revive_layout_changed", effect = "rejected", feedback_session_id = "another-script"}
death_tick(27.15)
assert(receipt("supply-after-death") == nil, "another session's transaction feedback must be ignored")
revive_status = {reason = "revive_request_dispatched", input_action = "revive", dispatched = true,
    feedback_session_id = ctx.tick.script_id}
death_tick(27.2)
assert(revive_calls == 2 and receipt("supply-after-death") == nil)
ctx.game.character.hp = 100
death_tick(28)
assert(ctx.state.bot.mode ~= "dead" and receipt("supply-after-death")._ok)
assert(receipt("hunt-no-dialog")._ok == false, "old failed commands do not resume after revival")
ctx.game.character.hp = 0
death_tick(29, request("hunt-cancelled", "hunt"), request("stop-while-dead", "stop"))
death_tick(29.1)
assert(revive_calls == 2 and ctx.state.bot.mode == "dead")
assert(receipt("hunt-cancelled")._reason == "revive_cancelled" and receipt("stop-while-dead")._ok)
death_tick(30, request("hunt-second-death", "hunt"))
death_tick(30.1)
assert(revive_calls == 3, "a new command can request revive during a later death")
death_tick(30.2, request("concurrent-supply", "supply"))
assert(receipt("concurrent-supply")._reason == "revive_busy")
death_tick(40.1)
assert(revive_calls == 3 and receipt("hunt-second-death")._reason == "revive_not_confirmed",
    "an observed dispatch must finish with an explicit timeout, not a replay")
ctx.game.character.hp = 100
death_tick(41)
assert(receipt("hunt-second-death")._ok == false and ctx.state.bot.mode ~= "hunt")
ctx.game.character.hp = 0
player.revive = function() return true, "already_requested" end
death_tick(42, request("existing-revive", "hunt"))
death_tick(42.1)
assert(receipt("existing-revive")._reason == "revive_request_in_flight",
    "an existing revive intent is distinct from a dispatch that timed out")

ctx.game.character.hp = 100
death_tick(43, request("revive-alive", "revive"))
assert(receipt("revive-alive")._reason == "character_alive")
ctx.game.character.hp = nil
death_tick(43.5, request("revive-unknown", "revive"))
assert(receipt("revive-unknown")._reason == "character_unavailable")
ctx.game.character.hp = 0
local wrong = request("revive-wrong", "revive")
wrong.session_id = "wrong"
death_tick(44, wrong)
assert(receipt("revive-wrong")._reason == "session_mismatch")
local old_supply = request("old-session-supply", "supply")
old_supply.session_id = "wrong"
death_tick(44.5, old_supply)
assert(receipt("old-session-supply")._reason == "session_mismatch" and not ctx.state.revive_pending,
    "a stale supply command must not start recovery or supply")
local wrong_character = request("revive-character", "revive")
wrong_character.character_id = "99"
death_tick(45, wrong_character)
assert(receipt("revive-character")._reason == "character_changed")
local explicitly_bound_revive = request("revive-explicit", "revive")
explicitly_bound_revive.session_id, explicitly_bound_revive.character_id = ctx.tick.script_id, "7"
death_tick(46, explicitly_bound_revive, request("revive-duplicate", "revive"))
assert(receipt("revive-duplicate")._reason == "revive_busy")
ctx.game.character.hp = 100
death_tick(47)
assert(receipt("revive-explicit")._ok and ctx.state.bot.mode ~= "revive")

-- A survival sidecar can clear its item intent after the dynamic session has
-- already observed the previous frame's occupied slot. Native revive rejects
-- that pre-dispatch race as input_busy; retry it within the existing window,
-- but never replay after dispatch feedback belongs to this session.
ctx.game.character.hp = 0
revive_status = {}
local busy_attempts, calls_before_busy = 0, revive_calls
player.revive = function()
    revive_calls = revive_calls + 1
    busy_attempts = busy_attempts + 1
    if busy_attempts == 1 then return false, "input_busy" end
    return true
end
death_tick(48, request("revive-after-potion", "hunt"))
death_tick(48.1)
assert(busy_attempts == 1 and receipt("revive-after-potion") == nil,
    "input_busy is a known pre-dispatch admission rejection")
death_tick(48.2)
assert(busy_attempts == 1, "input_busy retry must retain the existing 0.2 second backoff")
death_tick(48.31)
assert(busy_attempts == 2 and revive_calls == calls_before_busy + 2,
    "input_busy must retry within the existing three-second admission window")
revive_status = {reason = "revive_request_dispatched", input_action = "revive", dispatched = true,
    feedback_session_id = ctx.tick.script_id}
death_tick(48.4)
death_tick(48.7)
assert(busy_attempts == 2, "a dispatched revive must never be replayed")
ctx.game.character.hp = 100
death_tick(49)
assert(receipt("revive-after-potion")._ok and ctx.state.bot.mode ~= "dead")

-- Quick idle must not dispatch idle actions or acknowledge the mailbox while
-- the native release is unresolved, even when reading a previous ready fact.
local coordinator, report, navigation_fact
ctx.shared = {
    read = function(topic)
        if topic == "bot.primary_goal" then return coordinator end
        if topic == "bot.navigate_result" then return navigation_fact end
    end,
    publish = function(topic, value)
        if topic == "bot.primary_executor" then report = value end
        return true
    end,
}
local quick_idle = request("quick-idle-release", "stop")
quick_idle.session_id, quick_idle.character_id, quick_idle.source = ctx.tick.script_id, "7", "cli"
quick_idle.created_ms, quick_idle.ttl = os.time() * 1000, 16
revive_status = {}
local blocked_move = request("quick-move-during-supply", "move")
blocked_move.session_id, blocked_move.character_id = ctx.tick.script_id, "7"
blocked_move.move_kind, blocked_move.target = "map", tostring(ctx.game.world.map_id)
ctx.state.bot.supply_inflight = "test-supply"
death_tick(49.5, blocked_move)
assert(receipt(blocked_move.id)._reason == "supply_busy" and not ctx.state.primary_move_handoff)
ctx.state.bot.supply_inflight = nil
local idle_before_request = idle_calls
coordinator = {session_id = "resident-primary-goal", value = {kind = "idle", status = "ready",
    executor_session_id = ctx.tick.script_id, request_id = "old"}}
death_tick(50, quick_idle)
assert(receipt(quick_idle.id) == nil and report.kind == "idle" and report.request_id == quick_idle.id)
assert(idle_calls == idle_before_request)
coordinator.value.request_id, coordinator.value.status = quick_idle.id, "waiting_release"
death_tick(50.1)
assert(receipt(quick_idle.id) == nil and idle_calls == idle_before_request)
coordinator.value.status = "ready"
death_tick(50.2)
assert(receipt(quick_idle.id)._ok and idle_calls == idle_before_request)
local move_handoff = request("quick-move-gated", "move")
move_handoff.session_id, move_handoff.character_id = ctx.tick.script_id, "7"
move_handoff.move_kind, move_handoff.target = "map", tostring(ctx.game.world.map_id)
local original_move_result = io_module.move_result
io_module.move_result = function(_, id, reason)
    assert(id == move_handoff.id and reason == "move_timeout")
    return true
end
death_tick(50.3, move_handoff)
assert(receipt(move_handoff.id)._ok and report.request_id == move_handoff.id and report.kind == "navigate")
assert(ctx.state.primary_move_handoff == move_handoff.id and moves[#moves] == "player_stop")
coordinator.value.kind, coordinator.value.request_id, coordinator.value.status = "navigate", move_handoff.id, "waiting_release"
death_tick(50.4)
assert(ctx.state.primary_move_handoff == move_handoff.id, "move cannot enter its action lane during old release")
coordinator.value.status = "ready"
death_tick(50.5)
assert(ctx.state.primary_move_handoff == nil and ctx.state.quick_move.id == move_handoff.id)
ctx.state.quick_move.deadline = 50.55
death_tick(50.6)
assert(not ctx.state.quick_move and ctx.state.primary_idle_release)
coordinator.value.kind, coordinator.value.request_id, coordinator.value.status = "idle", nil, "waiting_release"
death_tick(50.7)
assert(ctx.state.primary_idle_release and idle_calls == idle_before_request, "a navigation terminal cannot bypass the idle release gate")
coordinator.value.status = "ready"
death_tick(50.8)
assert(not ctx.state.primary_idle_release and idle_calls == idle_before_request)

local unknown = request("quick-idle-unresolved-transaction", "stop")
unknown.session_id, unknown.character_id, unknown.source = ctx.tick.script_id, "7", "cli"
unknown.created_ms, unknown.ttl = os.time() * 1000, 16
revive_status = {input_action = "auto_ap", dispatched = true, effect = "unknown", feedback_session_id = ctx.tick.script_id}
local old_move_count = #moves
death_tick(51, unknown)
assert(receipt(unknown.id) == nil and report.status == "transaction_unknown")
assert(#moves == old_move_count, "wait without clearing or replaying the old transaction")
unknown.created_ms = 0
coordinator.value.request_id = unknown.id
death_tick(51.1)
assert(receipt(unknown.id)._reason == "transaction_unknown" and idle_calls == idle_before_request)
assert(ctx.state.primary_idle_request == unknown, "receipt timeout cannot grant action authority")
revive_status.effect, revive_status.feedback_session_id = "confirmed", "other-owner"
death_tick(51.2)
assert(ctx.state.primary_idle_request._transaction_unknown == "auto_ap" and #moves == old_move_count)
revive_status.feedback_session_id = ctx.tick.script_id
coordinator.value.status = "waiting_release"
death_tick(51.3)
assert(ctx.state.primary_idle_request == unknown and not ctx.state.primary_idle_request._transaction_unknown)
assert(#moves > old_move_count and idle_calls == idle_before_request, "confirmed transaction can now release its inputs")
coordinator.value.status = "ready"
death_tick(51.4)
assert(not ctx.state.primary_idle_request and receipt(unknown.id)._reason == "transaction_unknown", "late success cannot rewrite timeout receipt")

-- The mailbox controller never repeats the worker's command and only acknowledges
-- its correlated outcome after revocation and native release have both settled.
ctx.state.bot.config.resident_equipment_enabled = 0
ctx.behavior_sessions = {navigate = "nav-worker"}
local worker = {status = "running", control_released = false}
ctx.tick.session_status = function(id) assert(id == "nav-worker"); return worker end
local remote_move = request("remote-navigation", "move")
remote_move.session_id, remote_move.character_id = ctx.tick.script_id, "7"
remote_move.move_kind, remote_move.target = "map", tostring(ctx.game.world.map_id)
local finished = 0
io_module.move_result = function(_, id, reason)
    assert(id == remote_move.id and reason == nil)
    finished = finished + 1
    return true
end
death_tick(52, remote_move)
assert(report.delegate_session_id == "nav-worker" and report.request_id == remote_move.id and report.move_kind == "map")
coordinator.value = {kind = "navigate", status = "ready", controller_session_id = ctx.tick.script_id,
    executor_session_id = "nav-worker", request_id = remote_move.id, generation = 23}
death_tick(52.1)
assert(not ctx.state.primary_move_handoff)
navigation_fact = {session_id = "other", value = {request_id = remote_move.id, status = "arrived", generation = 23}}
death_tick(52.2)
assert(finished == 0 and report.delegate_session_id == "nav-worker")
navigation_fact.session_id, navigation_fact.value.generation = "nav-worker", 22
death_tick(52.3)
assert(finished == 0 and report.delegate_session_id == "nav-worker", "an unrelated generation is not a move result")
navigation_fact.value.generation = 23
death_tick(52.4)
assert(finished == 0 and report.delegate_session_id == nil)
coordinator.value.executor_session_id = ctx.tick.script_id
death_tick(52.5)
assert(finished == 0, "coordinator reassignment is not native release")
worker.control_released = true
death_tick(52.6)
assert(finished == 1 and not ctx.state.quick_move and report.kind == "idle")

io_module.move_result = original_move_result
io_module.poll, io_module.publish, io_module.event = saved_poll, saved_publish, saved_event
idle.step, follow_crossmap.step, game = saved_idle, saved_crossmap, saved_game
