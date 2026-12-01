local runner = require("lib.growth_resident")
local ap = require("lib.ap_guard")
local sp = require("lib.skill_allocator")
local calls = 0
local old_ap, old_sp = ap.step, sp.step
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
assert(runner.main(resident, "ap").reason == "admission_unavailable" and calls == 2)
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
primary.value.kind = "idle"
local report = runner.main(resident, "ap")
assert(report.window == "controller:30" and report.reason == "checked" and calls == 3)
facts["bot.growth_admission"] = nil
world.now = 2
assert(runner.main(resident, "ap").reason == "admission_unavailable" and calls == 3)
resident.state.ap_guard = {pending = {}}
assert(runner.main(resident, "ap").reason == "checked" and calls == 4, "owned pending result can still be observed")
ap.step, sp.step, world_module.observe = old_ap, old_sp, observe
