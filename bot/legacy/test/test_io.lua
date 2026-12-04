package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local io_module = require("lib.io")
local state_module = require("legacy.lib.state")
local world_module = require("lib.world")
local saved_open = io.open
local saved_execute, saved_rename, saved_remove, saved_time = os.execute, os.rename, os.remove, os.time
local files, queue_paths, modified_at, failed_writes, open_counts = {}, {}, {}, {}, {}
local root = "tmp/bot-io-test"

local function open_fake(path, mode)
    open_counts[path] = (open_counts[path] or 0) + 1
    mode = mode or "r"
    if mode:find("r") and files[path] == nil and not mode:find("+") then return nil end
    local buffer = mode:find("r") and files[path] or mode:find("a") and (files[path] or "") or ""
    local cursor = 1
    local handle = {}
    function handle:lines()
        return function()
            if cursor > #buffer then return nil end
            local ending = buffer:find("\n", cursor, true) or (#buffer + 1)
            local line = buffer:sub(cursor, ending - 1)
            cursor = ending + 1
            return line
        end
    end
    function handle:read(format)
        if format == "*a" then return buffer end
        if format == "*l" then
            if cursor > #buffer then return nil end
            local ending = buffer:find("\n", cursor, true) or (#buffer + 1)
            local line = buffer:sub(cursor, ending - 1)
            cursor = ending + 1
            return line
        end
        return nil
    end
    function handle:write(value)
        if failed_writes[path] then return nil, "simulated write failure" end
        buffer = buffer .. tostring(value)
        return self
    end
    function handle:seek(whence)
        if whence == "end" then return #buffer end
    end
    function handle:close()
        files[path] = buffer
        return true
    end
    return handle
end

io.open = open_fake
os.execute = function() error("shell must not be called") end
os.rename = function(source, destination)
    if files[source] == nil then return nil, "missing source" end
    if files[destination] ~= nil then return nil, "File exists" end
    files[destination] = files[source]
    modified_at[destination] = modified_at[source]
    files[source], modified_at[source] = nil, nil
    return true
end
os.remove = function(path)
    files[path] = nil
    return true
end

local function add_command(seq, id, body, mtime)
    local path = root .. "/queue/slot" .. seq .. ".cmd"
    if mtime then body = body .. "created_ms=" .. math.floor(mtime * 1000) .. "\n" end
    files[path] = body
    return path
end

local context = {tick = {script_id = "test-session"}, state = {bot_root = root,
    bot = { phase = "recover", resident = {module = "sp", status = "unknown", reason = "skill_up_unknown"}},
    started_at = 1}}
local valid_path = add_command(1, "c1", "id=c1\nkind=status\nttl=0\nsource=host\n")
local commands = assert(io_module.poll(context, 1))
assert(#commands == 1 and commands[1].id == "c1" and commands[1].kind == "status")
commands[1]._ok = true
context.state.receipt_outbox = commands
context.state.force_publish = true
assert(io_module.publish(context, {character = {}}, 1))
assert(files[root .. "/queue/done/c1"] == "ok\n" and files[valid_path] == nil)
assert(files[root .. "/state.json"]:find('"last_command":null', 1, true))
assert(files[root .. "/state.json"]:find('"session_id":"test-session"', 1, true))
assert(files[root .. "/state.json"]:find('"resident":{"module":"sp","reason":"skill_up_unknown","status":"unknown"}', 1, true))

local duplicate_path = add_command(2, "c1", "id=c1\nkind=stop\nttl=0\nsource=host\n")
commands = assert(io_module.poll(context, 2))
assert(#commands == 1 and not commands[1]._ok and commands[1]._reason == "duplicate_id" and commands[1]._skip_receipt)
assert(files[duplicate_path] == nil and files[root .. "/queue/done/c1"] == "ok\n")

local invalid_path = add_command(3, "c2", "id=c2\nkind=unknown\nttl=0\nsource=host\n")
commands = assert(io_module.poll(context, 2))
assert(#commands == 1 and not commands[1]._ok and commands[1]._reason == "unknown_kind")
context.state.receipt_outbox = commands
context.state.force_publish = true
assert(io_module.publish(context, {character = {}}, 2))
assert(files[root .. "/queue/rejected/c2"] == "rejected=unknown_kind\n" and files[invalid_path] == nil)

local fresh_path = add_command(4, "c4", "id=c4\nkind=hunt\nttl=1\nsource=cli\n", saved_time())
commands = assert(io_module.poll(context, 2.5))
assert(#commands == 1 and commands[1]._ok)
context.state.receipt_outbox = commands
context.state.force_publish = true
assert(io_module.publish(context, {character = {}}, 2.5))
assert(files[root .. "/queue/done/c4"] == "ok\n" and files[fresh_path] == nil)

local expired_path = add_command(5, "c3", "id=c3\nkind=hunt\nttl=1\nsource=cli\n", saved_time() - 5)
commands = assert(io_module.poll(context, 3))
assert(#commands == 1 and not commands[1]._ok and commands[1]._reason == "expired")
context.state.receipt_outbox = commands
context.state.force_publish = true
assert(io_module.publish(context, {character = {}}, 3))
assert(files[root .. "/queue/rejected/c3"] == "rejected=expired\n" and files[expired_path] == nil)

add_command(6, "c5", "id=c5\nkind=status\nttl=0\nsource=host\n")
commands = assert(io_module.poll(context, 4))
assert(#commands == 1 and commands[1]._ok)
context.state.receipt_outbox = commands
context.state.force_publish = true
failed_writes[root .. "/queue/done/c5.tmp"] = true
assert(io_module.publish(context, {character = {}}, 4))
failed_writes[root .. "/queue/done/c5.tmp"] = nil
assert(files[root .. "/queue/done/c5"] == nil)
assert(context.state.bot.last_error == "receipt_write_failed")
assert(files[root .. "/events.jsonl"]:find("receipt_write_failed", 1, true))
assert(#context.state.receipt_outbox == 1)
context.state.force_publish = true
assert(io_module.publish(context, {character = {}}, 5))
assert(files[root .. "/queue/done/c5"] == "ok\n" and #context.state.receipt_outbox == 0)
assert(files[root .. "/events.jsonl"]:find('io/rename_retry', 1, true))
files[root .. "/queue/slot8.processing"] = "id=interrupted\nkind=stop\nttl=0\nsource=host\n"
commands = assert(io_module.poll(context, 6))
assert(#commands == 1 and not commands[1]._ok and commands[1]._reason == "interrupted")
context.state.receipt_outbox = commands
context.state.force_publish = true
assert(io_module.publish(context, {character = {}}, 6))
assert(files[root .. "/queue/rejected/interrupted"] == "rejected=interrupted\n")
-- combat objects 指令：逗号分隔的 object_id 应被接受，非法段/空段被拒绝。
local combat_ok = add_command(7, "combat-ok", "id=combat-ok\nkind=combat\nttl=30\nsource=cli\n"
    .. "session_id=session\ncharacter_id=7\nmode=objects\nobject_ids=1000000004,1000000005\n", saved_time())
commands = assert(io_module.poll(context, 7))
assert(#commands == 1 and commands[1]._ok, "valid combat object ids must be accepted")
context.state.receipt_outbox = commands
context.state.force_publish = true
assert(io_module.publish(context, {character = {}}, 7))
assert(files[root .. "/queue/done/combat-ok"] == "ok\n" and files[combat_ok] == nil)

local combat_bad = add_command(7, "combat-bad", "id=combat-bad\nkind=combat\nttl=30\nsource=cli\n"
    .. "session_id=session\ncharacter_id=7\nmode=objects\nobject_ids=1000000004,\n", saved_time())
commands = assert(io_module.poll(context, 7))
assert(#commands == 1 and not commands[1]._ok and commands[1]._reason == "invalid_object_ids")
context.state.receipt_outbox = commands
context.state.force_publish = true
assert(io_module.publish(context, {character = {}}, 7))
assert(files[root .. "/queue/rejected/combat-bad"] == "rejected=invalid_object_ids\n" and files[combat_bad] == nil)

local before_empty_scan = 0
for slot = 1, 8 do
    before_empty_scan = before_empty_scan + (open_counts[root .. "/queue/slot" .. slot .. ".processing"] or 0)
        + (open_counts[root .. "/queue/slot" .. slot .. ".cmd"] or 0)
end
assert(#assert(io_module.poll(context, 6.5)) == 0)
local after_empty_scan = 0
for slot = 1, 8 do
    after_empty_scan = after_empty_scan + (open_counts[root .. "/queue/slot" .. slot .. ".processing"] or 0)
        + (open_counts[root .. "/queue/slot" .. slot .. ".cmd"] or 0)
end
assert(after_empty_scan - before_empty_scan == 16, "empty queue opens each slot only once")
local _, retry_events = files[root .. "/events.jsonl"]:gsub('"type":"io/rename_retry"', "")
assert(retry_events == 1, "repeated GUI rename retries must not append an event every publish")
context.state.force_publish = true
assert(io_module.publish(context, {character = {}}, 63))
local _, later_retry_events = files[root .. "/events.jsonl"]:gsub('"type":"io/rename_retry"', "")
assert(later_retry_events == 2 and files[root .. "/events.jsonl"]:find('"count":', 1, true),
    "periodic retry summary must include accumulated occurrences")

local clock = 1000
os.time = function() return clock end
local timing = {tick = {index = 1, delta = 0.04}, state = {bot_root = root, bot = { behavior_kind = "hunt"}, hunt_action = "patrol", force_publish = true}}
assert(io_module.publish(timing, {character = {}}, 100))
clock = 1002; timing.state.force_publish = true
assert(io_module.publish(timing, {character = {}}, 101))
assert(not files[root .. "/events.jsonl"]:find('"type":"tick/slow"', 1, true))
clock = 1005; timing.tick.index = 2; timing.state.force_publish = true
assert(io_module.publish(timing, {character = {}}, 102))
local events = files[root .. "/events.jsonl"]
assert(events:find('"type":"tick/slow"', 1, true) and events:find('"wall_gap_seconds":3', 1, true))
assert(events:find('"reason":"unknown"', 1, true) and events:find('"budget_ms":null', 1, true))
clock = 1008; timing.state.force_publish = true
assert(io_module.publish(timing, {character = {}}, 103))
local _, slow_count = files[root .. "/events.jsonl"]:gsub('"type":"tick/slow"', "")
assert(slow_count == 1, "slow candidate reports are rate limited")
clock = 1065; timing.state.force_publish = true
assert(io_module.publish(timing, {character = {}}, 104))
_, slow_count = files[root .. "/events.jsonl"]:gsub('"type":"tick/slow"', "")
assert(slow_count == 2, "a new candidate is recorded after the rate limit")
os.time = saved_time

files["/work/bot/config.conf"] = "follow_distance=99\n"
files["/work/bot/checkpoint.conf"] = "mode=hunt\ntarget=12\nmap_id=7\n"
local state = state_module.new()
local function mode_of(bot) return bot.phase or bot.behavior_kind or "idle" end
assert(mode_of(state) == "recover" and state.config.follow_distance == 99)
assert(state.checkpoint.mode == "hunt" and state.last_error == nil)
files["/work/bot/checkpoint.conf"] = nil
assert(state_module.new().last_error == "checkpoint_invalid_or_missing")
assert(state_module.apply(state, {kind = "follow", target = "12"}))
assert(mode_of(state) == "follow" and state.target == "12")
assert(state.phase == nil and state.behavior_kind == "follow",
    "behavior commands must not write the business phase")
assert(state_module.apply(state, {kind = "status"}) and mode_of(state) == "follow")
assert(state_module.apply(state, {kind = "hunt"}) and mode_of(state) == "hunt" and state.target == nil)
assert(state.phase == nil and state.behavior_kind == "hunt", "hunt is projected from the behavior kind")
assert(state_module.apply(state, {kind = "move", move_kind = "map", target = "3"})
    and mode_of(state) == "travel" and state.phase == "travel" and state.behavior_kind == "idle",
    "quick move keeps its business phase while the behavior command stays idle")
assert(state_module.apply(state, {kind = "follow", target = "12"}) and mode_of(state) == "follow" and state.target == "12")
local stopped = 0
state.player = {stop = function() stopped = stopped + 1; return true end}
assert(state_module.apply(state, {kind = "stay"}) and mode_of(state) == "idle" and stopped == 1)
assert(state.phase == nil and state.behavior_kind == "idle", "stay clears phase and projects idle")
assert(state_module.apply(state, {kind = "stop"}) and mode_of(state) == "idle" and state.target == nil and stopped == 2)
assert(not state_module.transition(state, "invalid", "test"))
assert(state_module.transition(state, "dead", "test") and mode_of(state) == "dead")

local function observe_completeness(ready, monsters_complete, monsters, drops_complete, drops, exp)
    return world_module.observe({
        tick = {time = 1},
        state = {bot_root = root, bot = {target = "Missing"}},
        game = {
            world = {ready = ready, map_id = 7, scene_generation = 2},
            character = {id = 44, exp = exp},
            scene = {
                players = {}, players_complete = true,
                monsters_complete = monsters_complete, monsters = monsters,
                drops_complete = drops_complete, drops = drops,
            },
        },
    })
end

local complete_world = observe_completeness(true, true, {}, true, {}, 100)
assert(complete_world.monsters_complete == true and complete_world.drops_complete == true
    and complete_world.metrics_complete == true)
assert(complete_world.owner.present == false and complete_world.metrics_targets_complete == false
    and complete_world.metrics_exp_attributable == false,
    "complete native lists do not prove targets or experience attribution")
local complete_world_after_exp = observe_completeness(true, true, {}, true, {}, 200)
assert(complete_world_after_exp.metrics_targets_complete == false
    and complete_world_after_exp.metrics_exp_attributable == false,
    "experience changes and an absent owner must not infer attribution")

assert(observe_completeness(true, false, {}, true, {}).metrics_complete == false)
assert(observe_completeness(true, true, {}, false, {}).metrics_complete == false)
assert(observe_completeness(true, true, nil, true, {}).metrics_complete == false)
assert(observe_completeness(true, true, {}, true, "not-a-list").metrics_complete == false)
local unknown_completeness = observe_completeness(true, nil, {}, nil, {})
assert(unknown_completeness.metrics_complete == nil
    and unknown_completeness.metrics_targets_complete == false
    and unknown_completeness.metrics_exp_attributable == false)
local unready_completeness = observe_completeness(false, false, nil, false, nil)
assert(unready_completeness.metrics_complete == nil
    and unready_completeness.metrics_targets_complete == nil
    and unready_completeness.metrics_exp_attributable == nil)

files[root .. "/config.conf"] = "follow_distance=99\n"
local world = world_module.observe({
    tick = {time = 1}, state = {bot_root = root, bot = {target = "Other"}},
    game = {
        world = {ready = true, map_id = 7, scene_generation = 2},
        character = {id = 44, name = "Bot", x = 2, y = 3, hp = 9, level = 31, job = 110,
            str = 35, dex = 4, int = 4, luk = 4, ability_points = 5, skill_points = 7,
            skills = {["1001004"] = {level = 1, master_level = 20}}, skills_complete = true},
        scene = {
            players_complete = true,
            players = {
                {id = 12, name = "Owner", x = 5, y = 7},
                {id = 13, name = "Other", x = 2, y = 8},
            },
            monsters = {{id = 20, template_id = 100, x = 10, y = 11, hp = 5, max_hp = 10}},
            drops = {{id = 30, item_id = 400, x = 12, y = 13, landed = true}},
        },
        inventory = {items = {{item_id = 200, quantity = 4}}},
    },
})
assert(world.ready and world.map_id == 7 and world.scene_generation == 2)
assert(world.owner.present and world.owner.name == "Other" and world.owner.distance == 5)
assert(world.monsters_known == true and world.mobs[1].hp_percent == 50
    and world.drops[1].landed and world.inventory[1].quantity == 4)
assert(world.character.max_hp == nil and world.character.platform == nil)
assert(world.character.id == 44 and world.character.name == "Bot" and world.character.job == 110)
assert(world.character.ap == 5 and world.character.ability_points == 5
    and world.character.sp == 7 and world.character.skill_points == 7)
assert(world.character.strength == 35 and world.character.dexterity == 4
    and world.character.intelligence == 4 and world.character.luck == 4)
assert(world.character.skills_complete == true and world.character.skills["1001004"].level == 1)
assert(world.mobs[1].hp_sequence == nil and world.mobs[1].hp_source == nil)
local hp_context = {game = {world = {ready = true}, scene = {monsters = {
    {object_id = 41, template_id = 100, hp_percent = 83, hp_sequence = 7, hp_source = "server_mob_hp"},
    {object_id = 42, template_id = 100},
}}}}
for _ = 1, 2 do
    local mobs = world_module.observe(hp_context).mobs
    assert(mobs[1].object_id == 41 and mobs[1].hp_percent == 83 and mobs[1].hp_sequence == 7
        and mobs[1].hp_source == "server_mob_hp")
    assert(mobs[2].object_id == 42 and mobs[2].hp_percent == nil and mobs[2].hp_sequence == nil
        and mobs[2].hp_source == nil)
end
local unavailable_owner = world_module.observe({
    state = {bot_root = root, bot = {target = "Missing"}},
    game = {world = {ready = true}, scene = {players = {}, players_complete = false}},
})
assert(unavailable_owner.owner == nil and unavailable_owner.monsters_known == false)
local absent_owner = world_module.observe({
    state = {bot_root = root, bot = {target = "Missing"}},
    game = {world = {ready = true}, scene = {players = {}, players_complete = true}},
})
assert(absent_owner.owner.present == false)

local event_path = root .. "/events.jsonl"
local opens = open_counts[event_path] or 0
assert(io_module.event(context, "ordinary", {}))
assert(open_counts[event_path] == opens + 1, "ordinary event append opens the file once")
local large_event = {text = string.rep("x", 600 * 1024)}
assert(io_module.event(context, "test", large_event))
assert(io_module.event(context, "test", large_event))
assert(files[root .. "/events.1.jsonl"]:find('"type":"test"', 1, true))
assert(files[event_path]:find('"type":"test"', 1, true))

-- R5：主控的 resident 调度与行为相位直连已删除，原“假模块驱动 main 编排”的
-- 断言只验证已删语义，随之删除；托管运行时的主控契约由 test_hosted_main.lua 覆盖。

io.open = saved_open
os.execute, os.rename, os.remove = saved_execute, saved_rename, saved_remove
print("bot io/state/world tests ok")
