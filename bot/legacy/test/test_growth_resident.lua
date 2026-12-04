local runner = require("legacy.lib.growth_resident")
local growth_arbiter = require("legacy.lib.growth_arbiter")
local plugin = require("legacy.lib.plugin")
local ap = require("legacy.lib.ap_guard")
local sp = require("legacy.lib.skill_allocator")
local equipment = require("legacy.lib.equipment")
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
local control = {value = {
    kind = "idle", phase = nil, status = "ready", character_id = 7, controller_session_id = "controller",
    growth_window = "controller:30", scene_generation = 5,
}}
local grant = {session_id = "controller", value = {
    worker = "ap", window = "controller:30", session_id = "this-ap", scene_generation = 5,
    controller_session_id = "controller",
}}
local owner = {status = "running", control_released = false}
local facts = {["bot.controller_context"] = control}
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
grant.value.scene_generation, control.value.scene_generation = 5, 6
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
control.value.scene_generation, control.value.phase, control.value.kind = 5, "supply_hold", "supply"
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
control.value.phase, control.value.kind, control.value.growth_window = nil, "idle", "different-window"
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
control.value.growth_window, control.value.controller_session_id = "controller:30", "old-idle"
assert(runner.main(resident, "ap").reason == "admission_denied" and calls == 2)
control.value.controller_session_id = "controller"
local report = runner.main(resident, "ap")
assert(report.window == "controller:30" and report.reason == "checked" and report.demand == nil and calls == 3)
facts["bot.growth_admission"] = nil
world.now = 2.5
assert(runner.main(resident, "ap").reason == "admission_unavailable" and calls == 3)
resident.state.ap_guard = {pending = {}}
assert(runner.main(resident, "ap").reason == "checked" and calls == 4, "owned pending result can still be observed")

-- T4.2b 租约门禁：admission 窗口有效但还没收到 decision.grant 时不提交事务，
-- 报告 claiming/arbiter_pending 且 blocking=true（避免控制器提前撤销 claim）；
-- 观察到 grant 的下一 tick 才调用 worker step。
local bus = {events = {}, cursor = 0, next_seq = 0}
function bus.publish(topic, value, options)
    for key, field in pairs(value) do
        assert(type(field) == "boolean" or type(field) == "number" or type(field) == "string",
            "arbitration payload field must be scalar: " .. tostring(key))
    end
    bus.next_seq = bus.next_seq + 1
    bus.events[#bus.events + 1] = {seq = bus.next_seq, topic = topic, value = value,
        level = options and options.level or "normal", source = "test", published_ms = 0}
    return bus.next_seq
end
function bus.poll()
    local batch, next_seq = {}, bus.cursor
    for _, event in ipairs(bus.events) do
        if event.seq > bus.cursor then
            batch[#batch + 1] = {seq = event.seq, topic = event.topic, value = event.value,
                level = event.level, source = event.source, published_ms = event.published_ms}
            next_seq = event.seq
            if #batch >= 32 then break end
        end
    end
    bus.cursor = next_seq
    return {events = batch, next = next_seq}
end
local function inject(topic, value)
    bus.next_seq = bus.next_seq + 1
    bus.events[#bus.events + 1] = {seq = bus.next_seq, topic = topic, value = value, level = "normal",
        source = "controller", published_ms = 0}
end

local gate_facts = {
    ["bot.controller_context"] = {value = {
        kind = "idle", phase = nil, status = "ready", character_id = 7, controller_session_id = "controller",
        growth_window = "controller:40", scene_generation = 5,
    }},
    ["bot.growth_admission"] = {session_id = "controller", value = {
        worker = "ap", window = "controller:40", session_id = "gate-ap", scene_generation = 5,
        controller_session_id = "controller",
    }},
}
local gate_report
local gate = {
    state = {bot_root = "tmp/bot-growth-resident-gate", bot = {config = {resident_ap_enabled = 1}}},
    game = ctx.game,
    events = bus,
    tick = {time = 0, index = 0, script_id = "gate-ap", scene_generation = 5,
        session_status = function() return {status = "running", control_released = true} end},
    shared = {read = function(topic) return gate_facts[topic] end,
        publish = function(topic, value) assert(topic == "bot.growth.ap"); gate_report = value; return true end},
}
local gate_spec = growth_arbiter.spec("ap", {"auto_ap"}, function(context)
    return runner.main(context, "ap")
end)
local claimed = plugin.run(gate, gate_spec)
assert(claimed.status == "claiming" and claimed.reason == "arbiter_pending" and claimed.blocking == true
    and claimed.window == "controller:40" and calls == 4,
    "an admitted window without the lease must not submit")
assert(gate_report == claimed)
gate.tick.time, gate.tick.index = 1, 1
plugin.run(gate, gate_spec)
local intent = bus.events[1]
assert(intent and intent.topic == "intent.normal" and intent.value.plugin == "growth:ap"
    and intent.value.slots == "auto_ap" and intent.value.ttl_ms == 10000 and intent.value.exclusive == true,
    "the gate must request an exclusive normal lease")
assert(calls == 4 and gate_report.blocking == true and gate_report.reason == "arbiter_pending")
inject("decision.grant", {plugin = "growth:ap", request_id = intent.value.request_id, intent = "growth",
    level = "normal", reason = "grant", score = 0.9, slots = "auto_ap"})
gate.tick.time, gate.tick.index = 2, 2
local committed = plugin.run(gate, gate_spec)
assert(committed.status == "idle" and committed.reason == "checked" and calls == 5,
    "the granted worker submits the transaction on the next tick")
assert(committed.blocking == false and gate.state.finished_growth_window == "controller:40")

-- supply 收货许可（R1f-2b-2b-2）：controller_context 直接投影 supply 窗口 token，
-- 只有 phase=supply_hold、kind=supply、status=ready、token 匹配且 deadline 未过期时
-- 装备 worker 才获得窗口；不再依赖 coordinator 发布的 bot.primary_goal。
do
    local old_equipment_step, old_equipment_wants = equipment.step, equipment.wants
    local equipment_calls = 0
    equipment.wants = function() return false end
    equipment.step = function()
        equipment_calls = equipment_calls + 1
        return {status = "idle", reason = "checked"}
    end
    local supply_control = {kind = "supply", phase = "supply_hold", status = "ready", character_id = 7,
        controller_session_id = "controller", growth_window = "controller:50", scene_generation = 5,
        growth_supply_token = "supply-token"}
    local supply_grant = {session_id = "controller", value = {
        worker = "equipment", window = "controller:50", session_id = "this-equipment", scene_generation = 5,
        controller_session_id = "controller", equipment_ref = "eq|1", workflow_token = "supply-token",
        workflow_deadline = os.time() + 30,
    }}
    local supply_facts = {["bot.controller_context"] = {value = supply_control},
        ["bot.growth_admission"] = supply_grant}
    local supply_resident = {
        state = {bot = {config = {resident_equipment_enabled = 1}}, store = {}},
        game = ctx.game,
        tick = {script_id = "this-equipment", scene_generation = 5, session_status = function(id)
            assert(id == "controller")
            return {status = "running", control_released = true}
        end},
        shared = {
            read = function(topic) return supply_facts[topic] end,
            publish = function(topic, report)
                assert(topic == "bot.growth.equipment" and report.worker == "equipment")
                return true
            end,
        },
    }
    world.now = 3.5
    supply_control.growth_supply_token = "other-token"
    assert(runner.main(supply_resident, "equipment").reason == "admission_denied" and equipment_calls == 0,
        "a mismatched supply token must not open the equipment window")
    supply_control.growth_supply_token = "supply-token"
    supply_control.status = "waiting_release"
    assert(runner.main(supply_resident, "equipment").reason == "admission_denied" and equipment_calls == 0,
        "a non-ready controller must not open the equipment window")
    supply_control.status = "ready"
    supply_grant.value.workflow_deadline = os.time() - 1
    assert(runner.main(supply_resident, "equipment").reason == "admission_denied" and equipment_calls == 0,
        "an expired supply window must not open the equipment window")
    supply_grant.value.workflow_deadline = os.time() + 30
    local supply_report = runner.main(supply_resident, "equipment")
    assert(supply_report.window == "controller:50" and supply_report.reason == "checked" and equipment_calls == 1,
        "a ready matching supply window admits the equipment worker")
    equipment.step, equipment.wants = old_equipment_step, old_equipment_wants
end
ap.step, sp.step, ap.wants, world_module.observe = old_ap, old_sp, old_wants, observe

-- Model a client restart after the original callback has admitted a transaction,
-- without trusting its old Lua memory or interpreting timeout as rejection.
local receipt = require("legacy.lib.growth_receipt")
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
