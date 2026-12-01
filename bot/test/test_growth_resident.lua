local runner = require("lib.growth_resident")
local ap = require("lib.ap_guard")
local sp = require("lib.skill_allocator")
local calls = 0
local old_ap, old_sp, old_wants = ap.step, sp.step, ap.wants
local wants, probes = false, 0
ap.wants = function() probes = probes + 1; return wants end
ap.step = function() calls = calls + 1; return {status = "idle", reason = "checked"} end
sp.step = function() error("worker failure") end
local ctx = {state = {}, game = {player = {status = function()
    return {slots = {item = {}}, held = {}}
end}}}
local world = {ready = true, now = 0, character = {hp = 1, max_hp = 1, mp = 1, max_mp = 1}, inventory = {}}
local status, reason = runner.step(ctx, world, "ap", nil)
assert(status == "waiting" and reason == "admission_unavailable" and calls == 0)
status, reason = runner.step(ctx, world, "ap", "sp")
assert(reason == "admission_denied" and calls == 0)
status, reason = runner.step(ctx, world, "ap", "ap")
assert(status == "idle" and reason == "checked" and calls == 1)
runner.step(ctx, world, "ap", "ap")
assert(calls == 1)
assert(not pcall(runner.step, {state = {}, game = ctx.game}, world, "sp", "sp"))
world.now = 1
runner.step(ctx, world, "ap", "ap")
assert(calls == 2)
local world_module = require("lib.world")
local observe = world_module.observe
world.character.id = 7
world_module.observe = function() return world end
local primary = {session_id = "resident-primary-goal", value = {
    kind = "idle", status = "ready", generation = 9, character_id = 7, executor_session_id = "controller",
    controller_session_id = "controller", growth_window = "controller:30", scene_generation = 5,
}}
local grant = {session_id = "controller", value = {
    worker = "ap", window = "controller:30", generation = 9, session_id = "this-ap", scene_generation = 5,
}}
local owner = {status = "running", control_released = false}
local facts = {["bot.primary_goal"] = primary}
local resident = {
    state = {bot = {config = {resident_ap_enabled = 1}}}, game = ctx.game,
    tick = {script_id = "this-ap", scene_generation = 5, session_status = function(id)
        assert(id == "controller")
        return owner
    end},
    shared = {
        read = function(topic) return facts[topic] end,
        publish = function(topic, report)
            assert(topic == "bot.growth.ap" and report.worker == "ap")
            return true
        end,
    },
}
local quiet = runner.main(resident, "ap")
assert(quiet.reason == "admission_unavailable" and quiet.demand == false and calls == 2 and probes == 1)
wants = true
assert(runner.main(resident, "ap").demand == false and probes == 1)
world.now = 1.5
local demand = runner.main(resident, "ap")
assert(demand.demand == true and demand.character_id == 7 and demand.scene_generation == 5 and calls == 2)
facts["bot.growth_admission"] = grant
assert(runner.main(resident, "ap").reason == "controller_release_pending" and calls == 2)
owner.control_released = true
grant.value.session_id = "other-ap"
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
grant.value.session_id, grant.value.scene_generation = "this-ap", 6
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
grant.value.scene_generation, primary.value.generation = 5, 10
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
primary.value.generation, primary.value.kind = 9, "supply"
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
primary.value.kind, primary.value.growth_window = "idle", "different-window"
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
primary.value.growth_window, primary.value.executor_session_id = "controller:30", "old-idle"
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
primary.value.executor_session_id = "controller"
local report = runner.main(resident, "ap")
assert(report.window == "controller:30" and report.reason == "checked" and report.demand == nil and calls == 3)
facts["bot.growth_admission"] = nil
world.now = 2.5
assert(runner.main(resident, "ap").reason == "admission_unavailable" and calls == 3)
resident.state.ap_guard = {pending = {}}
assert(runner.main(resident, "ap").reason == "checked" and calls == 4, "owned pending result can still be observed")
ap.step, sp.step, ap.wants, world_module.observe = old_ap, old_sp, old_wants, observe

-- Model a client restart after the original callback has admitted a transaction,
-- without trusting its old Lua memory or interpreting timeout as rejection.
local receipt = require("lib.growth_receipt")
for _, module in ipairs({ap, sp}) do
    local is_ap = module == ap
    local path = "tmp/bot-growth-" .. (is_ap and "ap" or "sp") .. "-receipt-test.lua"
    assert(not receipt.load(path), "fixture starts without an unresolved receipt")
    local submitted = 0
    local function submit(id)
        assert(is_ap or id == 1001004)
        submitted = submitted + 1
        assert(receipt.load(path), "receipt must precede staging")
        return true
    end
    local game = {player = {stop = function() end, auto_ap = submit, skill_up = submit}}
    local original = {state = {growth_receipt_path = path}, game = game}
    local character = {id = 44, job = 100, level = 10, ap = 5, sp = 1, strength = 10, dexterity = 4,
        intelligence = 4, luck = 4, skills_complete = true, skills = {}}
    local observation = {ready = true, character = character, scene_generation = 5, now = 9}
    assert(module.step(original, observation).status == "claiming" and submitted == 1)
    local restarted = {state = {growth_receipt_path = path}, game = game}
    local key = is_ap and "ap_guard" or "skill_allocator"
    restarted.state[key] = {unknown = assert(receipt.load(path))}
    observation.scene_generation, observation.now = 17, 2
    assert(module.step(restarted, observation, true).status == "unknown" and submitted == 1)
    character.id = 45
    character.ap, character.strength = 0, 15
    character.sp, character.skills["1001004"] = 0, {level = 1}
    assert(module.step(restarted, observation, true).status == "unknown" and receipt.load(path))
    character.id = 44
    module.step(restarted, observation, true)
    assert(not receipt.load(path) and submitted == 1, "matched live proof clears but never resubmits")
end
