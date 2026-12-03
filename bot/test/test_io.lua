package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local io_module = require("lib.io")
local state_module = require("lib.state")
local function bot_mode(bot) return bot.phase or bot.behavior_kind or "idle" end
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

local main_file = assert(saved_open("bot/main.lua", "r"))
local main_source = main_file:read("*a")
main_file:close()
local rewritten_source, replacements = main_source:gsub("local function main%(context%)", "function __test_main(context)", 1)
assert(replacements == 1, "main entry signature changed")
local calls, selected_mob, selected_drop = {}, {}, nil
local metrics_observations = {}
local created_mover
local sustain_handled, movement_result, resident_module = false, "done", nil
local combat_result, combat_reason, follow_action = "done", nil, nil
local target_platform, mover_stopped, pending_commands = 1, false, {}
local last_set_path_edges
local scene_generation = 1
local fake_modules = {
    ["lib.io"] = {
        platform_error = nil,
        event = function() calls[#calls + 1] = "event"; return true end,
        poll = function()
            calls[#calls + 1] = "poll"
            local commands = pending_commands
            pending_commands = {}
            return commands
        end,
        publish = function() calls[#calls + 1] = "publish"; return true end,
    },
    ["lib.state"] = {
        new = function() error("unexpected state initialization") end,
        apply = function(state, command)
            if command.kind == "follow" then
                state.phase, state.behavior_kind, state.target = nil, "follow", command.target
            elseif command.kind == "hunt" then
                state.phase, state.behavior_kind, state.target = nil, "hunt", nil
            elseif command.kind == "move" then
                local follow = command.move_kind ~= "map"
                state.phase, state.behavior_kind = follow and "follow" or "travel", "idle"
                state.target = follow and (command.move_kind .. ":" .. command.target) or nil
            elseif command.kind == "travel" then
                state.phase, state.target = "travel", command.target
            elseif command.kind == "stop" or command.kind == "stay" then
                state.phase, state.behavior_kind, state.target = nil, "idle", nil
            end
            return true
        end,
        transition = function(state, mode)
            if mode == "idle" or mode == "hunt" or mode == "follow" then
                state.phase, state.behavior_kind = nil, mode
            else
                state.phase = mode
            end
            return true
        end,
    },
    ["lib.world"] = {observe = function() calls[#calls + 1] = "observe"; return {
        ready = true, scene_generation = scene_generation, character = {x = 1, y = 2, hp = 50, on_ground = true},
    } end},
    ["lib.terrain"] = {
        build = function() calls[#calls + 1] = "build"; return {} end,
        platform_at = function(_, x) return x == 1 and 1 or target_platform end,
        plan = function(_, from, to)
            calls[#calls + 1] = "plan"
            if from == to then return {} end
            return {{kind = "walk", from = from, to = to, x = 1, destination = 20, rise = 0}}
        end,
    },
    ["lib.move"] = {
        new = function()
            calls[#calls + 1] = "new"
            if created_mover then return created_mover end
            return nil, "not_implemented"
        end,
        set_path = function(_, edges)
            calls[#calls + 1] = "set_path"
            last_set_path_edges = edges
            mover_stopped = false
            return true
        end,
        step = function()
            calls[#calls + 1] = "move"
            return mover_stopped and "done" or movement_result
        end,
        stop = function()
            calls[#calls + 1] = "stop"
            mover_stopped = true
            return true
        end,
    },
    ["lib.follow"] = {update = function()
        calls[#calls + 1] = "follow"
        return follow_action
    end},
    ["lib.combat"] = {
        select = function() calls[#calls + 1] = "select"; return selected_mob end,
        step = function(_, _, mob)
            assert(mob == selected_mob, "selected mob must reach combat.step")
            calls[#calls + 1] = "combat"
            return combat_result, combat_reason
        end,
    },
    ["lib.resident"] = {step = function()
        calls[#calls + 1] = "sustain"
        return {module = resident_module, block_dynamic = sustain_handled}
    end},
    ["lib.hunt"] = {step = function() calls[#calls + 1] = "patrol"; return "running" end,
        observe_visit = function() end},
    ["lib.metrics"] = {
        new = function() return {} end,
        observe = function(_, _, sample)
            metrics_observations[#metrics_observations + 1] = sample
            return true
        end,
        event = function() return true end,
        flush = function() return true end,
        target = function() return true end,
        visit = function() return true end,
    },
    ["lib.loot"] = {
        select = function() calls[#calls + 1] = "loot_select"; return selected_drop end,
        step = function(_, _, drop)
            assert(drop == selected_drop, "selected drop must reach loot.step")
            calls[#calls + 1] = "loot_step"
            return "done"
        end,
    },
    defaults = {},
}
local runtime_require = require
local environment = setmetatable({}, {__index = _G})
environment.require = function(name)
    if name == "lib.hunt_phase" or name == "lib.follow_phase" then
        return assert(loadfile("bot/" .. name:gsub("%.", "/") .. ".lua", "t", environment))()
    end
    return fake_modules[name] or runtime_require(name)
end
local main_chunk = assert(load(rewritten_source, "bot/main.lua", "t", environment))
main_chunk()
local pipeline_context = {
    tick = {time = 10},
    state = {
        bot = { behavior_kind = "hunt", config = {metrics_enabled = 0}}, graph = {}, graph_generation = 1,
        mover = {}, last_poll = 10, started_at = 1,
    },
    game = {character = {action_idle = true, movement = {max_speed = 100, max_jump_height = 50}},
        player = {move = function() return true end, skill = function() return true end,
            status = function() return {held = {}, slots = {item = {}}} end,
            stop = function() return true end,
            jump = function(value) assert(value == false); return true end,
            pickup = function(value) assert(value == false); return true end,
            use_item = function(value) assert(value == nil); return true end}},
    scene = {terrain = {status = "available", navigation = {model = {stand_height = 5}}}},
}
calls = {}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,select,combat,publish")
calls, movement_result = {}, "running"
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,select,combat,publish")
calls, movement_result, combat_result = {}, "done", "running"
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,select,combat,publish")
calls, movement_result, combat_result, selected_mob, selected_drop = {}, "done", "done", nil, {}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,select,loot_select,stop,publish")
calls = {}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,select,loot_select,loot_step,publish")
calls, sustain_handled = {}, true
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,publish")

metrics_observations = {}
local metrics_early_context = {
    tick = {time = 15},
    state = {
        bot = { behavior_kind = "idle", config = {metrics_enabled = 1}},
        last_poll = 15, started_at = 1,
        metrics_visit = {map_id = 7, generation = 1, platform = 1},
    },
    game = {player = {
        move = function(value) assert(value == nil); return true end,
        skill = function(value) assert(value == nil); return true end,
        jump = function(value) assert(value == false); return true end,
        pickup = function(value) assert(value == false); return true end,
        use_item = function(value) assert(value == nil); return true end,
        stop = function() return true end,
    }},
}
calls = {}
environment.__test_main(metrics_early_context)
assert(table.concat(calls, ",") == "observe,sustain,publish")
assert(#metrics_observations == 1 and metrics_observations[1].ready == false,
    "resident early return must invalidate an unprojected metrics window")
assert(metrics_early_context.state.metrics_visit == nil)

-- equipment 首次接管必须由 main 清理既有动态 mover/follow/hunt 输入，不影响装备自己的 mover。
calls, resident_module = {}, "equipment"
pipeline_context.state.mover = {}
pipeline_context.state.navigation = {active = true}
pipeline_context.state.path_target = {platform = 2}
pipeline_context.state.follow_rope_exit = {phase = "wait"}
pipeline_context.state.hunt_action, pipeline_context.state.hunt_drop = "combat", {object_id = 1}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,stop,publish")
assert(pipeline_context.state.mover == nil and pipeline_context.state.navigation == nil
    and pipeline_context.state.path_target == nil and pipeline_context.state.follow_rope_exit == nil
    and pipeline_context.state.hunt_action == nil and pipeline_context.state.hunt_drop == nil,
    "equipment takeover must release every dynamic owner")

calls, sustain_handled, resident_module = {}, false, nil
local recovery_context = {
    tick = {time = 20},
    state = {bot = { phase = "recover", config = {metrics_enabled = 0}}, last_poll = 20, started_at = 1},
    game = {character = {action_idle = true, movement = {max_speed = 100, max_jump_height = 50}},
        player = {move = function() return true end, skill = function() return true end,
            status = function() return {held = {}, slots = {item = {}}} end,
            stop = function() return true end,
            jump = function(value) assert(value == false); return true end,
            pickup = function(value) assert(value == false); return true end,
            use_item = function(value) assert(value == nil); return true end}},
    scene = {terrain = {status = "available", navigation = {model = {stand_height = 5}}}},
}
environment.__test_main(recovery_context)
assert(bot_mode(recovery_context.state.bot) == "idle")
assert(table.concat(calls, ",") == "observe,sustain,build,event,publish")
assert(recovery_context.state.mover == nil, "recovery must not require or create a mover")

follow_action = nil
recovery_context.state.bot.phase, recovery_context.state.bot.behavior_kind = nil, "follow"
recovery_context.tick.time, calls = 20.1, {}
environment.__test_main(recovery_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,publish", table.concat(calls, ","))
assert(recovery_context.state.mover == nil and recovery_context.state.mover_attempt_generation == nil,
    "no follow action must not create a mover")

follow_action, recovery_context.tick.time, calls = {kind = "wait", reason = "within_distance"}, 20.2, {}
environment.__test_main(recovery_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,publish")
assert(recovery_context.state.mover_attempt_generation == nil, "wait must not create a mover")

selected_mob, selected_drop = nil, nil
recovery_context.state.bot.phase, recovery_context.state.bot.behavior_kind = nil, "hunt"
recovery_context.tick.time, calls = 20.3, {}
environment.__test_main(recovery_context)
assert(table.concat(calls, ",") == "observe,sustain,select,loot_select,new,publish")
assert(recovery_context.state.mover_attempt_generation == 1, "patrol must attempt to create a mover")

selected_mob, selected_drop = {}, nil
local hunt_action_context = {
    tick = {time = 20.35},
    state = {bot = { behavior_kind = "hunt", config = {metrics_enabled = 0}}, graph = {}, graph_generation = 1,
        last_poll = 20.35, started_at = 1},
    game = {character = {movement = {max_speed = 100, max_jump_height = 50}}},
    scene = {terrain = {status = "available", navigation = {model = {stand_height = 5}}}},
}
calls = {}
environment.__test_main(hunt_action_context)
assert(table.concat(calls, ",") == "observe,sustain,select,new,publish")
assert(hunt_action_context.state.mover == nil and hunt_action_context.state.mover_attempt_generation == 1)

recovery_context.state.mover_attempt_generation = nil
follow_action = {kind = "move", x = 20, y = 2, stop_distance = 40}
recovery_context.state.bot.phase, recovery_context.state.bot.behavior_kind = nil, "follow"
recovery_context.tick.time, calls = 20.4, {}
environment.__test_main(recovery_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,new,publish")
assert(recovery_context.state.mover == nil and recovery_context.state.mover_attempt_generation == 1)

recovery_context.tick.time, calls = 20.45, {}
environment.__test_main(recovery_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,publish", "do not retry an unavailable mover each tick")

scene_generation, recovery_context.tick.time, calls = 2, 20.49, {}
environment.__test_main(recovery_context)
assert(table.concat(calls, ",") == "observe,sustain,build,follow,new,publish")
assert(recovery_context.state.graph_generation == 2 and recovery_context.state.mover_attempt_generation == 2,
    "a new scene generation permits one new mover attempt")
scene_generation = 1

created_mover, follow_action = {}, {kind = "move", x = 20, y = 2, stop_distance = 40}
local follow_context = {
    tick = {time = 20.5},
    state = {bot = { behavior_kind = "follow", config = {metrics_enabled = 0}}, graph = {}, graph_generation = 1,
        last_poll = 20.5, started_at = 1},
    game = {character = {movement = {max_speed = 100, max_jump_height = 50}}},
    scene = {terrain = {status = "available", navigation = {model = {stand_height = 5}}}},
}
calls = {}
environment.__test_main(follow_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,new,plan,set_path,move,publish")
assert(follow_context.state.mover == created_mover and follow_context.state.path_target.x == 20)
assert(last_set_path_edges and #last_set_path_edges == 1
    and last_set_path_edges[1].kind == "walk"
    and last_set_path_edges[1].destination == 20,
    "same-platform follow with an empty A* path must fall back to a direct walk edge")

selected_mob, selected_drop, created_mover, movement_result, combat_result = {}, {}, {}, "done", "done"
local combat_context = {
    tick = {time = 20.5},
    state = {bot = { behavior_kind = "hunt", config = {metrics_enabled = 0}}, graph = {}, graph_generation = 1,
        last_poll = 20.5, started_at = 1},
    game = {character = {movement = {max_speed = 100, max_jump_height = 50}}},
    scene = {terrain = {status = "available", navigation = {model = {stand_height = 5}}}},
}
calls = {}
environment.__test_main(combat_context)
assert(table.concat(calls, ",") == "observe,sustain,select,new,combat,publish")
assert(combat_context.state.mover == created_mover)

selected_mob, selected_drop, created_mover = nil, {}, {}
local loot_context = {
    tick = {time = 20.5},
    state = {bot = { behavior_kind = "hunt", config = {metrics_enabled = 0}}, graph = {}, graph_generation = 1,
        last_poll = 20.5, started_at = 1},
    game = {character = {movement = {max_speed = 100, max_jump_height = 50}}},
    scene = {terrain = {status = "available", navigation = {model = {stand_height = 5}}}},
}
calls = {}
environment.__test_main(loot_context)
assert(table.concat(calls, ",") == "observe,sustain,select,loot_select,new,loot_step,publish")
assert(loot_context.state.mover == created_mover)
created_mover = nil

local bot_memory = pipeline_context.state
bot_memory.mover = {}
bot_memory.bot.phase, bot_memory.bot.behavior_kind, sustain_handled = nil, "follow", false
bot_memory.path_target = {platform = 1, scene_generation = 1}
follow_action, calls = {kind = "wait", reason = "within_distance"}, {}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,stop,publish")
assert(bot_memory.path_target == nil)

bot_memory.mover.status = "running"
follow_action, bot_memory.path_target, calls = {kind = "move", x = 20, y = 2, stop_distance = 40},
    {platform = 1, scene_generation = 1, x = 20, y = 2}, {}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,move,publish")

follow_action, calls = {kind = "move", x = 50, y = 2, stop_distance = 40}, {}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,move,publish")
assert(bot_memory.path_target.x == 20, "sub-threshold same-platform movement should keep the path anchor")

follow_action, calls = {kind = "move", x = 70, y = 2, stop_distance = 40}, {}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,plan,set_path,move,publish")
assert(bot_memory.path_target.x == 70, "same-platform movement beyond stop_distance should replan")

target_platform, calls = 2, {}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,plan,set_path,move,publish")
assert(bot_memory.path_target.platform == 2 and bot_memory.path_target.scene_generation == 1
    and bot_memory.path_target.x == 70 and bot_memory.path_target.y == 2)
calls = {}
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,sustain,follow,move,publish")

bot_memory.bot.phase, bot_memory.bot.behavior_kind, bot_memory.bot.target = nil, "follow", "2"
bot_memory.path_target, bot_memory.last_poll = {platform = 2, scene_generation = 1}, 9
pending_commands, calls, mover_stopped = {{id = "switch-hunt", kind = "hunt", _ok = true, source = "host"}}, {}, false
selected_mob, selected_drop, movement_result = nil, nil, "running"
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,poll,stop,event,event,sustain,select,loot_select,patrol,publish")
assert(bot_mode(bot_memory.bot) == "hunt" and bot_memory.bot.target == nil)
assert(bot_memory.path_target == nil and mover_stopped)

bot_memory.bot.phase, bot_memory.bot.behavior_kind, bot_memory.bot.target = nil, "hunt", "2"
bot_memory.path_target, bot_memory.last_poll = {platform = 2, scene_generation = 1}, 9
pending_commands, calls, mover_stopped = {{id = "switch-follow", kind = "follow", target = "Other", _ok = true, source = "host"}}, {}, false
follow_action, target_platform, movement_result = {kind = "move", x = 20, y = 2}, 2, "done"
environment.__test_main(pipeline_context)
assert(table.concat(calls, ",") == "observe,poll,stop,event,event,sustain,follow,plan,set_path,move,publish")
assert(bot_mode(bot_memory.bot) == "follow" and bot_memory.bot.target == "Other")
assert(bot_memory.path_target.platform == 2 and not mover_stopped)

-- A visit observes the actual standing platform even when resident work
-- returns early. Terminal states still reach the observer before publication.
local visit_sample
fake_modules["lib.hunt"].observe_visit = function(_, world, platform, reason)
    visit_sample = {world.map_id, platform, reason}
end
local observed_hp = 50
fake_modules["lib.world"].observe = function()
    return {ready = true, map_id = 100, scene_generation = 1,
        character = {x = 1, y = 2, hp = observed_hp, on_ground = true}}
end
pipeline_context.state.bot.player = pipeline_context.game.player
pipeline_context.state.bot.phase, pipeline_context.state.bot.behavior_kind, sustain_handled = nil, "hunt", true
pipeline_context.state.hunt_visit = {}
environment.__test_main(pipeline_context)
assert(visit_sample[1] == 100 and visit_sample[2] == 1 and visit_sample[3] == nil)
pipeline_context.state.supply_retreat = {reason = "low"}
environment.__test_main(pipeline_context)
assert(visit_sample[2] == nil and visit_sample[3] == "retreat")
pipeline_context.state.supply_retreat = nil
pending_commands = {{id = "leave-hunt", kind = "stay", _ok = true, source = "host"}}
pipeline_context.state.last_poll = nil
environment.__test_main(pipeline_context)
assert(visit_sample[2] == nil and visit_sample[3] == "mode_changed")
pipeline_context.state.bot.phase, pipeline_context.state.bot.behavior_kind, observed_hp = nil, "hunt", 0
environment.__test_main(pipeline_context)
assert(visit_sample[2] == nil and visit_sample[3] == "death")

io.open = saved_open
os.execute, os.rename, os.remove = saved_execute, saved_rename, saved_remove
print("bot io/state/world tests ok")
