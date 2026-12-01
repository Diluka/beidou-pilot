local admission = require("lib.growth_admission")
local goal = {kind = "hunt", status = "ready", controller_session_id = "main", executor_session_id = "hunter",
    character_id = 7, generation = 4, scene_generation = 5}
local facts = {["bot.primary_goal"] = {session_id = "resident-primary-goal", value = goal}}
local engine = {held = {}, slots = {transaction = {}}}
local ap = {status = "running", control_released = true}
local sp = {status = "running", control_released = true}
local worker_status = {["side-ap"] = ap, ["side-sp"] = sp}
local ctx = {
    growth_sessions = {equipment = "side-equipment", ap = "side-ap", sp = "side-sp"},
    state = {bot = {config = {resident_equipment_enabled = 0}}},
    tick = {script_id = "main", time = 0, scene_generation = 5,
        session_status = function(id) return worker_status[id] end},
    game = {player = {status = function() return engine end}},
    shared = {read = function(topic) return facts[topic] end, publish = function(topic, value, ttl, scope)
        assert((topic == "bot.growth_admission" or topic == "bot.growth_retire") and ttl == 500 and scope == "role")
        facts[topic] = {session_id = "main", value = value}
        return true
    end},
}
local world = {ready = true, character = {id = 7, hp = 10}}
assert(not admission.step(ctx, world))
ctx.tick.time = 1
engine.held = {"left"}
assert(not admission.step(ctx, world) and not facts["bot.growth_admission"])
engine.held = {}
ctx.state.bot.supply_inflight = "supply"
assert(not admission.step(ctx, world) and not facts["bot.growth_admission"])
ctx.state.bot.supply_inflight = nil
assert(not admission.step(ctx, world), "idle workers must not interrupt hunt")
ctx.tick.time = 3
local request = {demand = true, character_id = 7, scene_generation = 5}
facts["bot.growth.ap"] = {session_id = "another-session", value = request}
assert(not admission.step(ctx, world), "demand from a replaced worker must not interrupt hunt")
facts["bot.growth.ap"].session_id = "side-ap"
request.character_id = 8
assert(not admission.step(ctx, world), "demand from another role must not interrupt hunt")
request.character_id, request.scene_generation = 7, 4
assert(not admission.step(ctx, world), "demand from a retired scene must not interrupt hunt")
request.scene_generation = 5
assert(admission.step(ctx, world) and not facts["bot.growth_admission"], "request must first withdraw the hunter")
local window = ctx.state.growth_lane.claim.window
assert(admission.step(ctx, world) and not facts["bot.growth_admission"])
goal.executor_session_id, goal.growth_window, goal.generation = "main", window, 5
engine.held = {"left"}
assert(admission.step(ctx, world) and not facts["bot.growth_admission"], "actual key release gates the grant")
engine.held = {}
assert(admission.step(ctx, world))
local grant = facts["bot.growth_admission"].value
assert(grant.worker == "ap" and grant.session_id == "side-ap" and grant.generation == 5 and grant.window == window)
facts["bot.growth.ap"] = {session_id = "another-session", value = {window = grant.window, blocking = false}}
ctx.tick.time = 3.1
assert(admission.step(ctx, world) and facts["bot.growth_admission"].value == grant)
facts["bot.growth.ap"].session_id = "side-ap"
ap.control_released = false
ctx.tick.time = 3.2
assert(admission.step(ctx, world) and facts["bot.growth_admission"].value == false)
ctx.tick.time = 3.3
assert(admission.step(ctx, world), "release confirmation cannot be inferred from grant revocation")
ap.control_released = true
ctx.tick.time = 3.4
assert(not admission.step(ctx, world) and ctx.state.growth_lane.claim == nil)
goal.growth_window, goal.executor_session_id = nil, "hunter"
ctx.tick.time = 4.5
facts["bot.growth.sp"] = {session_id = "side-sp", value = {demand = false, character_id = 7, scene_generation = 5}}
assert(not admission.step(ctx, world), "explicitly empty demand must allow long-running hunt")
facts["bot.growth.sp"].value.demand = true
assert(admission.step(ctx, world) and facts["bot.growth_admission"].value == false)
goal.growth_window, goal.executor_session_id, goal.generation = ctx.state.growth_lane.claim.window, "main", 6
assert(admission.step(ctx, world) and facts["bot.growth_admission"].value.worker == "sp")
sp.status = "cancelled"
ctx.tick.time = 4.6
assert(admission.step(ctx, world) and facts["bot.growth_admission"].value == false)
ctx.tick.time = 4.7
assert(not admission.step(ctx, world))
goal.growth_window, goal.executor_session_id = nil, "hunter"
ctx.tick.time = 6
facts["bot.growth.ap"] = {session_id = "side-ap", value = request}
assert(admission.step(ctx, world))
goal.growth_window, goal.executor_session_id, goal.generation = ctx.state.growth_lane.claim.window, "main", 7
assert(admission.step(ctx, world, true) and facts["bot.growth_admission"].value == false,
    "operator or supply preemption must beat a not-yet-granted window")
assert(not admission.step(ctx, world), "an ungranted window never owned input")
assert(not admission.retire_for_supply(ctx))
assert(facts["bot.growth_retire"].value.ap == "side-ap" and facts["bot.growth_retire"].value.sp == nil)
worker_status["side-equipment"] = {status = "completed", control_released = true}
ap.status = "completed"
assert(admission.retire_for_supply(ctx))

worker_status["side-equipment"].status, ap.status = "running", "running"
ctx.state.bot.config.resident_equipment_enabled = 1
ctx.state.supply_retreat = {status = "arrived"}
ctx.tick.time = 8
facts["bot.growth.equipment"] = {session_id = "side-equipment", value = request}
local scope = {token = "lease", equipment_ref = "eq1|purchased", expires_at = os.time() + 20}
goal.kind, goal.growth_window, goal.request_id = "supply", nil, scope.token
goal.workflow_token = scope.token
assert(not admission.step(ctx, world, false, scope), "a trade permit bars growth")
goal.workflow_token = nil
assert(admission.step(ctx, world, false, scope))
goal.growth_window, goal.generation = ctx.state.growth_lane.claim.window, 8
assert(admission.step(ctx, world, false, scope))
local equipment = facts["bot.growth_admission"].value
assert(equipment.worker == "equipment" and equipment.equipment_ref == scope.equipment_ref
    and equipment.workflow_token == scope.token and equipment.workflow_deadline == scope.expires_at)
assert(admission.step(ctx, world, true) and facts["bot.growth_admission"].value == false)
assert(not admission.step(ctx, world, true))
goal.growth_window = nil
ctx.tick.time = 10
assert(not admission.step(ctx, world, false, scope), "a scoped receipt cannot obtain a second equip grant")
print("independent growth admission and release: ok")
