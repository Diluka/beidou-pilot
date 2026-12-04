local admission = require("legacy.lib.growth_admission")
local control = {kind = "hunt", phase = nil, status = "ready", controller_session_id = "main",
    character_id = 7, scene_generation = 5}
local facts = {["bot.controller_context"] = {value = control}}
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
control.controller_session_id, control.growth_window = "main", window
engine.held = {"left"}
assert(admission.step(ctx, world) and not facts["bot.growth_admission"], "actual key release gates the grant")
engine.held = {}
assert(admission.step(ctx, world))
local grant = facts["bot.growth_admission"].value
assert(grant.worker == "ap" and grant.session_id == "side-ap" and grant.granted == true and grant.window == window)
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
control.growth_window = nil
ctx.tick.time = 4.5
facts["bot.growth.sp"] = {session_id = "side-sp", value = {demand = false, character_id = 7, scene_generation = 5}}
assert(not admission.step(ctx, world), "explicitly empty demand must allow long-running hunt")
facts["bot.growth.sp"].value.demand = true
assert(admission.step(ctx, world) and facts["bot.growth_admission"].value == false)
control.growth_window, control.controller_session_id = ctx.state.growth_lane.claim.window, "main"
assert(admission.step(ctx, world) and facts["bot.growth_admission"].value.worker == "sp")
sp.status = "cancelled"
ctx.tick.time = 4.6
assert(admission.step(ctx, world) and facts["bot.growth_admission"].value == false)
ctx.tick.time = 4.7
assert(not admission.step(ctx, world))
control.growth_window = nil
ctx.tick.time = 6
facts["bot.growth.ap"] = {session_id = "side-ap", value = request}
assert(admission.step(ctx, world))
control.growth_window, control.controller_session_id = ctx.state.growth_lane.claim.window, "main"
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
control.phase, control.kind, control.growth_window = "supply_hold", "supply", nil
control.growth_supply_token = "another-lease"
assert(not admission.step(ctx, world, false, scope), "a mismatched supply token must not open the equipment scope")
control.growth_supply_token, control.status = scope.token, "waiting_release"
assert(not admission.step(ctx, world, false, scope), "a non-ready controller must not open the equipment scope")
control.status = "ready"
assert(admission.step(ctx, world, false, scope))
control.growth_window = ctx.state.growth_lane.claim.window
assert(admission.step(ctx, world, false, scope))
local equipment = facts["bot.growth_admission"].value
assert(equipment.worker == "equipment" and equipment.equipment_ref == scope.equipment_ref
    and equipment.workflow_token == scope.token and equipment.workflow_deadline == scope.expires_at)
assert(admission.step(ctx, world, true) and facts["bot.growth_admission"].value == false)
assert(not admission.step(ctx, world, true))
control.growth_window = nil
ctx.tick.time = 10
assert(not admission.step(ctx, world, false, scope), "a scoped receipt cannot obtain a second equip grant")
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find('"bot.controller_context"', 1, true) ~= nil,
        "main must publish the controller context fact")
    assert(source:find('"controller/context"', 1, true) ~= nil,
        "main must audit controller context changes")
    local admission_file = assert(io.open("bot/legacy/lib/growth_admission.lua", "r"))
    local admission_source = admission_file:read("*a")
    admission_file:close()
    assert(admission_source:find('read("bot.controller_context")', 1, true) ~= nil,
        "growth admission must read the controller context fact")
    -- R1f-2b-2b-2：bot 运行时的 supply 收货许可改用 controller_context 事实，
    -- 不再消费 coordinator 发布的 bot.primary_goal；publisher 仍保留给外部补给工具。
    assert(admission_source:find('read("bot.primary_goal")', 1, true) == nil,
        "growth admission must not consume the coordinator goal fact")
    local resident_file = assert(io.open("bot/legacy/lib/growth_resident.lua", "r"))
    local resident_source = resident_file:read("*a")
    resident_file:close()
    assert(resident_source:find('read("bot.primary_goal")', 1, true) == nil,
        "growth workers must not consume the coordinator goal fact")
    local main_file = assert(io.open("bot/legacy/main.lua", "r"))
    local main_source = main_file:read("*a")
    main_file:close()
    assert(main_source:find("bot.primary_goal", 1, true) == nil,
        "main must not consume the coordinator goal fact")
    local coordinator_file = assert(io.open("bot/legacy/primary_coordinator.lua", "r"))
    local coordinator_source = coordinator_file:read("*a")
    coordinator_file:close()
    assert(coordinator_source:find('publish("bot.primary_goal"', 1, true) ~= nil,
        "the coordinator still publishes the goal projection for external supply tools")
end

-- R2：recover 等业务阶段不得被当作 idle 打开成长窗口（controller_context.phase）。
control.kind, control.phase = "idle", "recover"
ctx.state.supply_retreat = nil
facts["bot.growth.ap"] = {session_id = "side-ap", value = request}
request.demand = true
ctx.state.growth_lane.next_at = 0
ctx.tick.time = 12
assert(admission.step(ctx, world) == false and not ctx.state.growth_lane.claim,
    "a non-nil business phase must block growth admission")
control.phase = nil
assert(admission.step(ctx, world) == true and ctx.state.growth_lane.claim ~= nil,
    "nil phase with idle kind opens the window")

print("independent growth admission and release: ok")
