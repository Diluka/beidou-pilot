package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local advancement = require("lib.advancement")
local io_module = require("lib.io")
local world_module = require("lib.world")
local resident = require("lib.resident")
local move = require("lib.move")
local travel = require("lib.travel")
local combat = require("lib.combat")
local loot = require("lib.loot")

local thresholds = {
    [100] = 30,
    [200] = 30,
    [300] = 30,
    [400] = 30,
    [500] = 30,
    [110] = 70,
    [120] = 70,
    [130] = 70,
    [210] = 70,
    [220] = 70,
    [230] = 70,
    [310] = 70,
    [320] = 70,
    [410] = 70,
    [420] = 70,
    [510] = 70,
    [520] = 70,
    [111] = 120,
    [121] = 120,
    [131] = 120,
    [211] = 120,
    [221] = 120,
    [231] = 120,
    [311] = 120,
    [321] = 120,
    [411] = 120,
    [421] = 120,
    [511] = 120,
    [521] = 120,
}
for job, level in pairs(thresholds) do
    assert(not advancement.due({ job = job, level = level - 1 }), "advancement must not trigger below threshold")
    local due, expected = advancement.due({ job = job, level = level })
    assert(due and expected == level, "advancement must trigger at threshold")
end
assert(not advancement.due({ job = 0, level = 200 }), "first job must remain an external choice")
assert(not advancement.due({ job = 112, level = 200 }), "final jobs must not trigger another handover")
assert(not advancement.due({ job = 100 }), "missing levels must fail closed")

local saved = {
    poll = io_module.poll,
    publish = io_module.publish,
    event = io_module.event,
    observe = world_module.observe,
    resident = resident.step,
    move = move.stop,
    travel = travel.stop,
    combat = combat.step,
    loot = loot.step,
}
local resident_calls, poll_calls, queued_commands = 0, 0, nil
io_module.poll = function()
    poll_calls = poll_calls + 1
    local commands = queued_commands or {}
    queued_commands = nil
    return commands
end
io_module.publish = function(ctx)
    ctx._published = (ctx._published or 0) + 1
    ctx._last_resident = ctx.state.bot.resident
    return true
end
io_module.event = function(ctx, kind, data)
    ctx._events = ctx._events or {}
    ctx._events[#ctx._events + 1] = { kind = kind, data = data }
    return true
end
world_module.observe = function(ctx) return ctx._world end
resident.step = function(ctx)
    resident_calls = resident_calls + 1
    return ctx._resident_result or { module = "test", status = "waiting", block_dynamic = true }
end
move.stop = function(mover) mover.stopped = true end
travel.stop = function(state, ctx)
    state.stopped = true
    ctx.game.player.stop()
end
combat.step = function() return "done" end
loot.step = function() return "done" end

local file = assert(io.open("bot/main.lua"))
local tick = assert(load(file:read("*a") .. "\nreturn main", "bot/main.lua"))()
file:close()

local root_base = "tmp/advancement-test"
os.execute("rm -rf " .. root_base)
os.execute("mkdir -p " .. root_base)
local fingerprint_path = root_base .. "/route-bytes.json"
local fingerprint_file = assert(io.open(fingerprint_path, "wb"))
fingerprint_file:write("hello")
fingerprint_file:close()
local first_fingerprint = assert(advancement.route_fingerprint(fingerprint_path))
assert(first_fingerprint == "4f9f2cab", "route fingerprint must use stable FNV-1a 32-bit bytes")
assert(
    advancement.route_fingerprint(fingerprint_path) == first_fingerprint,
    "unchanged route bytes must retain their fingerprint"
)
fingerprint_file = assert(io.open(fingerprint_path, "wb"))
fingerprint_file:write("hello!")
fingerprint_file:close()
assert(
    advancement.route_fingerprint(fingerprint_path) ~= first_fingerprint,
    "changed route bytes must change their fingerprint"
)

local function context(mode, name, create_directory)
    local root = root_base .. "/" .. name
    os.execute("mkdir -p " .. root .. (create_directory == false and "" or "/advancement"))
    local stops = 0
    local player = {
        stop = function()
            stops = stops + 1
            return true
        end,
        move = function() return true end,
        skill = function() return true end,
    }
    local ctx = {
        tick = { time = 1, index = 1, script_id = "session-" .. name },
        state = {
            bot_root = root,
            started_at = 0,
            bot = {
                mode = mode,
                target = mode == "hunt" and nil or "Owner",
                player = player,
                config = {
                    metrics_enabled = 0,
                    memory_enabled = 0,
                    resident_equipment_enabled = 0,
                    resident_advancement_enabled = 1,
                    resident_ap_enabled = 1,
                    resident_sp_enabled = 1,
                },
            },
        },
        game = { player = player },
        _world = {
            ready = true,
            now = 1,
            map_id = 10000.0,
            scene_generation = 1,
            character = { id = 7.0, job = 100.0, level = 30.0, hp = 100, max_hp = 100 },
        },
    }
    ctx._stops = function() return stops end
    return ctx, root
end

local start_resident = resident_calls
for _, mode in ipairs({ "hunt", "follow", "travel" }) do
    local ctx, root = context(mode, mode)
    if mode == "travel" then
        ctx.state.travel = { goal = 20000 }
        local route = assert(io.open(root .. "/route.summon.json", "wb"))
        route:write('{"from":10000,"goal":20000,"legs":[]}\n')
        route:close()
    else
        ctx.state.mover = { loot = mode == "hunt" and { sweep = true } or nil }
    end
    assert(tick(ctx) == nil, mode .. " due tick must wait for supervisor acknowledgement")
    assert(
        ctx.state.advancement_handover and ctx.state.advancement_handover.written == true,
        mode .. " must persist a handover"
    )
    assert(ctx._stops() > 0, mode .. " must stop player input")
    assert(ctx.state.mover == nil and ctx.state.travel == nil, mode .. " must discard transient movement state")
    local handover = assert(io.open(root .. "/advancement/handover.conf")):read("*a")
    assert(
        handover:find("schema=1", 1, true)
            and handover:find("mode=" .. mode, 1, true)
            and handover:find("id=session-" .. mode .. "-100-30", 1, true)
            and handover:find("session_id=session-" .. mode, 1, true)
            and handover:find("from_job=100", 1, true)
            and handover:find("from_level=30", 1, true)
            and handover:find("character_id=7", 1, true)
            and handover:find("map_id=10000", 1, true)
            and handover:find("skill_template=auto", 1, true)
            and handover:find("config_fingerprint=absent", 1, true),
        mode .. " handover must contain the recovery identity and high-level intent"
    )
    if mode == "travel" then
        assert(handover:find("route_fingerprint=", 1, true), "travel handover must bind route bytes")
    else
        assert(not handover:find("route_fingerprint=", 1, true), "non-travel handover must omit route fingerprint")
    end
    if mode == "hunt" then
        assert(
            handover:find("hunt_plan_fingerprint=absent", 1, true),
            "hunt handover must bind the high-level hunt plan identity"
        )
    end
end
assert(resident_calls == start_resident, "advancement due must preempt resident/AP/SP in the same tick")
assert(poll_calls == 3, "active modes may poll the mailbox before saving the newest user intent")

local idle, idle_root = context("idle", "idle")
assert(tick(idle) == nil and resident_calls == start_resident + 1, "idle must not trigger advancement handover")
assert(io.open(idle_root .. "/advancement/handover.conf") == nil, "idle must not write a handover")

local gated, gated_root = context("idle", "resume-gated")
gated._world.character.job = 230
local gate = assert(io.open(gated_root .. "/advancement/resume-gate.conf", "w"))
gate:write("schema=1\nid=resume-gated\ntarget_job=230\n")
gate:close()
local resident_before_gate = resident_calls
queued_commands = { { id = "resume-hunt", kind = "hunt", source = "host", ttl = 0, _ok = true } }
assert(
    tick(gated) == nil and resident_calls == resident_before_gate,
    "fresh resume sessions must suppress resident AP/SP while the resume gate exists"
)
assert(
    gated.state.bot.resident.reason == "resume_point_guard" and gated.state.bot.mode == "hunt" and gated._stops() > 0,
    "resume gate must accept the high-level intent but keep physical dynamic work stopped"
)
local complete = assert(io.open(gated_root .. "/advancement/resume-complete.conf", "w"))
complete:write("schema=1\nid=resume-gated\nresume_session_id=wrong-session\n")
complete:close()
gated.tick.time, gated.tick.index = 2, 2
assert(
    tick(gated) == nil and resident_calls == resident_before_gate,
    "a completion marker for another Lua session must keep the resume guard active"
)
complete = assert(io.open(gated_root .. "/advancement/resume-complete.conf", "w"))
complete:write("schema=1\nid=resume-gated\nresume_session_id=session-resume-gated\n")
complete:close()
gated.tick.time, gated.tick.index = 3, 3
assert(
    tick(gated) == nil and resident_calls == resident_before_gate + 1,
    "a matching durable completion marker must release the resume guard"
)
local arrived, arrived_root = context("travel", "travel-already-arrived")
arrived._world.character.job = 230
arrived._resident_result = { module = "test", status = "waiting", block_dynamic = false }
arrived.state.bot.target = "Owner"
local arrived_route = assert(io.open(arrived_root .. "/route.summon.json", "w"))
arrived_route:write('{"from":10000,"goal":10000,"legs":[]}\n')
arrived_route:close()
assert(
    tick(arrived) == nil and arrived.state.bot.mode == "follow" and arrived.state.bot.target == "Owner",
    "an empty summon route at its goal must resume as follow instead of falling idle"
)
local resident_after_gate = resident_calls

local loading, loading_root = context("hunt", "identity-loading")
loading._world.ready, loading._world.map_id = false, nil
assert(tick(loading) == nil, "incomplete scene identity must stop before resident without publishing handover")
assert(
    io.open(loading_root .. "/advancement/handover.conf") == nil,
    "incomplete scene identity must not publish a structurally invalid handover"
)
assert(
    loading.state.bot.resident.reason == "advancement_identity_unavailable" and loading._stops() > 0,
    "incomplete scene identity must keep the active mode stopped"
)

local queued, queued_root = context("idle", "queued-hunt")
queued_commands = { { id = "hunt-1", kind = "hunt", source = "host", ttl = 0, _ok = true } }
assert(tick(queued) == nil, "queued hunt at a due boundary must enter handover in the same tick")
assert(
    queued.state.advancement_handover and queued.state.advancement_handover.mode == "hunt",
    "handover must preserve the accepted high-level hunt intent"
)
assert(
    resident_calls == resident_after_gate,
    "a due command transition must still preempt resident/AP/SP before the same tick allocation"
)
local queued_handover = assert(io.open(queued_root .. "/advancement/handover.conf")):read("*a")
assert(queued_handover:find("mode=hunt", 1, true), "queued high-level intent must be persisted")

local routed, routed_root = context("hunt", "explicit-route")
routed.state.bot.config.skill_template = "bishop"
routed._world.character.job = 200
assert(tick(routed) == nil)
local routed_handover = assert(io.open(routed_root .. "/advancement/handover.conf")):read("*a")
assert(
    routed_handover:find("skill_template=bishop", 1, true) and routed_handover:find("target_job=230", 1, true),
    "handover must bind the explicit irreversible route and target job"
)

local unavailable, unavailable_root = context("travel", "route-unavailable")
unavailable.state.travel = { goal = 20000 }
assert(tick(unavailable) == nil)
local unavailable_handover = assert(io.open(unavailable_root .. "/advancement/handover.conf")):read("*a")
assert(
    unavailable_handover:find("blocked_reason=travel_route_unavailable", 1, true),
    "unreadable travel routes must block automatic recovery"
)
assert(
    not unavailable_handover:find("route_fingerprint=", 1, true),
    "unreadable travel routes must not publish a fingerprint"
)

local combined, combined_root = context("travel", "route-combined")
combined.state.ap_guard = { pending = {} }
assert(tick(combined) == nil)
local combined_handover = assert(io.open(combined_root .. "/advancement/handover.conf")):read("*a")
assert(
    combined_handover:find("blocked_reason=resident_transaction_unresolved+travel_route_unavailable", 1, true),
    "resident transaction uncertainty must remain the primary travel block reason"
)

local ack_ctx, ack_root = context("hunt", "ack")
assert(tick(ack_ctx) == nil)
local handover = ack_ctx.state.advancement_handover
local ack = assert(io.open(ack_root .. "/advancement/ack.conf", "w"))
ack:write("id=wrong\nsession_id=", handover.session_id, "\n")
ack:close()
ack_ctx.tick.time, ack_ctx.tick.index = 2, 2
assert(tick(ack_ctx) == nil, "wrong acknowledgement ids must not end the session")
ack = assert(io.open(ack_root .. "/advancement/ack.conf", "w"))
ack:write("id=", handover.id, "\nsession_id=wrong\n")
ack:close()
ack_ctx.tick.time, ack_ctx.tick.index = 3, 3
assert(tick(ack_ctx) == nil, "wrong acknowledgement sessions must not end the session")
ack = assert(io.open(ack_root .. "/advancement/ack.conf", "w"))
ack:write("id=", handover.id, "\nsession_id=", handover.session_id, "\n")
ack:close()
ack_ctx.tick.time, ack_ctx.tick.index = 4, 4
assert(tick(ack_ctx) == "done", "matching acknowledgement must finish through the Runtime")
assert(ack_ctx._last_resident.status == "completed", "final state must be published before completion")

for _, unresolved in ipairs({ "ap", "sp", "equipment" }) do
    local ctx, root = context("hunt", "blocked-" .. unresolved)
    if unresolved == "ap" then
        ctx.state.ap_guard = { pending = {} }
    elseif unresolved == "sp" then
        ctx.state.skill_allocator = { unknown = {} }
    else
        ctx.state.equipment_runtime = { pending = {} }
    end
    assert(tick(ctx) == nil)
    local blocked = assert(io.open(root .. "/advancement/handover.conf")):read("*a")
    assert(
        blocked:find("blocked_reason=resident_transaction_unresolved", 1, true),
        unresolved .. " unresolved transaction must fence automatic recovery"
    )
    assert(
        ctx.state.bot.resident.status == "unknown" and ctx._stops() > 0,
        unresolved .. " unresolved transaction must remain stopped"
    )
end

local persisted, persisted_root = context("hunt", "blocked-persisted-equipment")
persisted.state.store = { equipment = { fence = { status = "pending" } } }
assert(tick(persisted) == nil)
local persisted_block = assert(io.open(persisted_root .. "/advancement/handover.conf")):read("*a")
assert(
    persisted_block:find("blocked_reason=resident_transaction_unresolved", 1, true),
    "a persisted equipment fence must block advancement before resident recovery"
)

local failed = context("follow", "write-failed", false)
assert(tick(failed) == nil, "handover write failure must not continue dynamic work")
assert(
    failed.state.advancement_handover.written == false
        and failed.state.advancement_handover.write_error == "handover_open_failed"
)
assert(failed._stops() > 0, "handover write failure must still release player inputs")
local calls_after_failure = resident_calls
os.execute("mkdir -p " .. failed.state.bot_root .. "/advancement")
failed.tick.time, failed.tick.index = 2, 2
assert(
    tick(failed) == nil and resident_calls == calls_after_failure,
    "failed handover must remain stopped without entering resident"
)
assert(
    failed.state.advancement_handover.written == true
        and io.open(failed.state.bot_root .. "/advancement/handover.conf") ~= nil,
    "transient handover write failures must retry the same identity"
)

local resumed, resumed_root = context("idle", "persisted-handover")
local pending_file = assert(io.open(resumed_root .. "/advancement/handover.conf", "w"))
pending_file:write(
    "schema=1\nid=old-session-100-30\nsession_id=",
    string.rep("a", 32),
    "\ncharacter_id=7\nfrom_job=100\nfrom_level=30\nmode=hunt\nmap_id=10000\ncreated_ms=1",
    "\nskill_template=auto\nconfig_fingerprint=absent\nhunt_plan_fingerprint=absent\n"
)
pending_file:close()
assert(
    tick(resumed) == nil and resumed.state.advancement_handover.session_id == string.rep("a", 32),
    "a fresh main session must adopt an existing handover and remain stopped"
)
assert(
    resident_calls == calls_after_failure,
    "a fresh session must not run resident while an older handover is pending"
)

io_module.poll, io_module.publish, io_module.event = saved.poll, saved.publish, saved.event
world_module.observe, resident.step, move.stop = saved.observe, saved.resident, saved.move
travel.stop, combat.step, loot.step = saved.travel, saved.combat, saved.loot
os.execute("rm -rf " .. root_base)
print("advancement tests passed")
