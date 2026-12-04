package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
package.loaded["legacy.lib.supply_controller"] = nil
local controller = require("legacy.lib.supply_controller")
local supply = require("legacy.lib.supply")

-- 1) 低水位观察仍走 lib.supply 的共享事实投影，模块不缓存观察结果。
do
    local original, seen_context, seen_world = supply.current
    supply.current = function(context, world)
        seen_context, seen_world = context, world
        return {status = "low", reason = "low", items = {{kind = "red"}}}
    end
    local context, world = {tick = {time = 1}}, {map_id = 2}
    local result = controller.check_supply(context, world)
    assert(result.status == "low" and #result.items == 1)
    assert(seen_context == context and seen_world == world, "controller must pass context/world through")
    supply.current = original
end

-- 2) 撤退现场可确认判定：世界、地图、场景代次、坐标与正 HP 缺一不可。
local function observed_world()
    return {ready = true, map_id = 2, scene_generation = 3,
        character = {x = 10, y = 20, hp = 100}}
end
assert(controller.retreat_observed(observed_world()))
do
    local world = observed_world(); world.ready = false
    assert(not controller.retreat_observed(world))
    world = observed_world(); world.map_id = nil
    assert(not controller.retreat_observed(world))
    world = observed_world(); world.scene_generation = "3"
    assert(not controller.retreat_observed(world))
    world = observed_world(); world.character = nil
    assert(not controller.retreat_observed(world))
    world = observed_world(); world.character.x = nil
    assert(not controller.retreat_observed(world))
    world = observed_world(); world.character.y = "20"
    assert(not controller.retreat_observed(world))
    world = observed_world(); world.character.hp = 0
    assert(not controller.retreat_observed(world))
    world = observed_world(); world.character.hp = nil
    assert(not controller.retreat_observed(world))
end

-- 3) 撤退记录：字段集合、source/handoff/resume 语义与主控原构造一致。
do
    local record = controller.retreat_record({reason = "low", request_id = "req-1",
        source = "resident_supply", handoff_id = "session-7-1", previous = "hunt",
        target = nil, travel_suspended = true})
    assert(record.reason == "low" and record.request_id == "req-1" and record.source == "resident_supply")
    assert(record.status == "withdrawing" and record.handoff_id == "session-7-1")
    assert(record.resume_kind == "hunt" and record.resume_target == nil and record.resume_suspended == true)
    local allowed = {reason = true, request_id = true, source = true, status = true, handoff_id = true,
        resume_kind = true, resume_target = true, resume_suspended = true}
    for key in pairs(record) do
        assert(allowed[key], "unexpected retreat record field " .. tostring(key))
    end

    record = controller.retreat_record({reason = "low", request_id = nil, source = "resident_supply",
        handoff_id = "session-7-2", previous = "follow", target = "owner", travel_suspended = nil})
    assert(record.resume_kind == "follow" and record.resume_target == "owner")
    assert(record.resume_suspended == nil and record.request_id == nil)

    record = controller.retreat_record({reason = "command", request_id = "req-2", source = "command",
        handoff_id = nil, previous = "hunt", target = nil, travel_suspended = true})
    assert(record.resume_kind == nil and record.resume_target == nil and record.handoff_id == nil)

    -- 无 survival 会话的 scoped handoff 不产生自动恢复语义。
    record = controller.retreat_record({reason = "low", request_id = nil, source = "resident_supply",
        handoff_id = nil, previous = "idle", target = nil, travel_suspended = false})
    assert(record.resume_kind == nil and record.resume_suspended == false)

    record = controller.retreat_record({reason = "low", request_id = nil, source = "map_binding",
        handoff_id = "session-7-3", previous = "follow", target = "owner", travel_suspended = nil})
    assert(record.resume_kind == nil and record.resume_target == "owner")
end

-- 4) 命令保护门禁：三种结果、守卫命令集合与低水位观察的调用时机。
do
    local calls = 0
    local function check(status)
        return function()
            calls = calls + 1
            return {status = status}
        end
    end
    assert(controller.command_gate("status", nil, "req-1", true, check("full")) == "ignore")
    assert(controller.command_gate("revive", nil, "req-1", true, check("full")) == "ignore")
    assert(calls == 0, "unguarded commands must not read the low-water fact")

    -- 补给请求未产生撤退：保护所有行为命令，不读低水位。
    local action, reason = controller.command_gate("move", nil, "req-1", true, check("full"))
    assert(action == "protect" and reason == "supply_protected" and calls == 0)

    -- 撤退进行中：保护命令。
    local retreat = {reason = "low", status = "withdrawing"}
    action = controller.command_gate("follow", retreat, nil, true, check("full"))
    assert(action == "protect" and reason == "supply_protected" and calls == 0)

    -- 撤退失败但现场不可确认：保护命令，不读低水位。
    retreat = {reason = "low", failed = "blocked"}
    action = controller.command_gate("hunt", retreat, nil, false, check("full"))
    assert(action == "protect" and calls == 0)

    -- 撤退失败且现场确认补给完整：允许离开 supply_hold。
    action = controller.command_gate("hunt", retreat, nil, true, check("full"))
    assert(action == "leave" and calls == 1)

    -- 仍低水位：保护。
    action, reason = controller.command_gate("hunt", retreat, nil, true, check("low"))
    assert(action == "protect" and reason == "supply_protected" and calls == 2)

    -- 自动补给 arrival 后只有 hunt 可以恢复；非 hunt 命令不消费 check_supply。
    local scoped = {reason = "low", status = "arrived", handoff_id = "session-7-1"}
    assert(controller.command_gate("hunt", scoped, nil, true, check("full")) == "leave")
    action = controller.command_gate("follow", scoped, nil, true, check("full"))
    assert(action == "protect" and calls == 3)

    -- 仍有外部补给请求时不能离开 hold。
    assert(controller.command_gate("hunt", retreat, "req-2", true, check("full")) == "protect")
    assert(calls == 3)
end

-- 5) 补给命令忙碌判定：quick move 优先，失败交接不占用。
do
    assert(controller.supply_busy(nil, nil) == nil)
    assert(controller.supply_busy({id = "quick"}, nil) == "move_busy")
    assert(controller.supply_busy({id = "quick"}, {handoff_id = "session-7"}) == "move_busy")
    assert(controller.supply_busy(nil, {handoff_id = "session-7"}) == "supply_in_flight")
    assert(controller.supply_busy(nil, {handoff_id = "session-7", failed = "blocked"}) == nil)
    assert(controller.supply_busy(nil, {reason = "low", status = "withdrawing"}) == nil)
end

-- 6) 地图绑定 supply guard：触发条件、危险地图与撤退归属。
do
    local guard = controller.map_binding_guard({status = "low", reason = "low"}, 2, 1, 2, nil)
    assert(guard and guard.reason == "low" and guard.dangerous_map and guard.retreat_required)
    local count = 0
    for _ in pairs(guard) do count = count + 1 end
    assert(count == 3, "supply guard decision must keep the legacy facts")

    -- 已在安全图：阻断回图但不自动撤退。
    guard = controller.map_binding_guard({status = "low", reason = "low"}, 2, 1, 1, nil)
    assert(guard and not guard.dangerous_map and not guard.retreat_required)

    -- scoped supply 由交接会话处理，主控不另起撤退。
    guard = controller.map_binding_guard({status = "low", reason = "low"}, 2, 1, 2, "survival-session")
    assert(guard and guard.dangerous_map and not guard.retreat_required)

    -- 观察错误阻断自动回图，但不触发撤退。
    guard = controller.map_binding_guard({status = "error", reason = "invalid_config"}, 2, 1, 2, nil)
    assert(guard and guard.reason == "invalid_config" and not guard.retreat_required)

    -- 旧计划错误仍按 supply_plan_required 阻断（#744 语义）。
    guard = controller.map_binding_guard({status = "not_configured", reason = "supply_plan_required"}, 2, 1, 1, nil)
    assert(guard and guard.reason == "supply_plan_required" and not guard.retreat_required)

    -- 只有 hunt_map 或只有 safe_map 的既有计划继续可用。
    guard = controller.map_binding_guard({status = "low", reason = "low"}, nil, 1, 2, nil)
    assert(guard and guard.dangerous_map)
    guard = controller.map_binding_guard({status = "low", reason = "low"}, nil, 1, 1, nil)
    assert(guard and not guard.dangerous_map)
    guard = controller.map_binding_guard({status = "low", reason = "low"}, 2, nil, 2, nil)
    assert(guard and guard.dangerous_map)

    assert(controller.map_binding_guard({status = "full", reason = "full"}, 2, 1, 2, nil) == nil)
end

-- 7) 撤退失败记录：failed 由主控先写，本函数写 status/protection_reason 与事件值。
do
    local retreat = {reason = "low", goal = 1, request_id = "req-1"}
    local fact = controller.retreat_failure_record(retreat, "blocked", 2, "session-1")
    assert(retreat.failed == nil, "failed is set by main before recording")
    assert(retreat.status == "holding" and retreat.protection_reason == "blocked")
    assert(fact.map_id == 2 and fact.goal == 1 and fact.reason == "blocked" and fact.result == "failed")
    assert(fact.session_id == "session-1" and fact.request_id == "req-1")
    local count = 0
    for _ in pairs(fact) do count = count + 1 end
    assert(count == 6, "supply/retreat failure event must keep the legacy payload")

    retreat = {reason = "command", cancelled = true, goal = 9}
    fact = controller.retreat_failure_record(retreat, "operator_stopped", 3, "session-2")
    assert(retreat.status == "stopped" and retreat.protection_reason == "operator_stopped")
    assert(fact.goal == 9 and fact.request_id == nil)
end

-- 8) main 接线与边界：判定/状态构造经模块，动作与事件派发仍留在主控。
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find('require("legacy.lib.supply_controller")', 1, true) ~= nil,
        "main must require lib.supply_controller")
    assert(source:find("supply_controller.check_supply(context, world)", 1, true) ~= nil,
        "main must read the low-water fact through the controller")
    assert(source:find("supply_controller.retreat_observed(world)", 1, true) ~= nil,
        "main must use the retreat observation predicate")
    assert(source:find("supply_controller.retreat_record(", 1, true) ~= nil,
        "main must construct the retreat record through the controller")
    assert(source:find("supply_controller.command_gate(", 1, true) ~= nil,
        "main must apply the command protection gate")
    assert(source:find("supply_controller.supply_busy(", 1, true) ~= nil,
        "main must apply the supply busy gate")
    assert(source:find("supply_controller.map_binding_guard(", 1, true) ~= nil,
        "main must apply the map-binding supply guard")
    assert(source:find("supply_controller.retreat_failure_record(", 1, true) ~= nil,
        "main must build the retreat failure event through the controller")
    assert(source:find("local function begin_retreat(reason, request_id, source)", 1, true) ~= nil,
        "main keeps retreat cleanup/action sequencing")
    assert(source:find("local function report_retreat_failure(retreat, reason)", 1, true) ~= nil,
        "main keeps retreat failure side effects")
    assert(source:find("check_supply()", 1, true) ~= nil,
        "main keeps the low-water wiring helper for call sites")
    assert(source:find('"supply_protected"', 1, true) == nil,
        "supply_protected decision is owned by the controller")
    assert(source:find('"supply_in_flight"', 1, true) == nil,
        "supply_in_flight decision is owned by the controller")
    assert(source:find('"supply/low"', 1, true) ~= nil and source:find('"supply/command"', 1, true) ~= nil
        and source:find('"supply/retreat"', 1, true) ~= nil,
        "main keeps supply event dispatch")

    local module_file = assert(io.open("bot/legacy/lib/supply_controller.lua", "r"))
    local module_source = module_file:read("*a")
    module_file:close()
    assert(module_source:find("player.", 1, true) == nil,
        "controller must not dispatch player input")
    assert(module_source:find("require(\"main\")", 1, true) == nil,
        "controller must not require main")
    assert(module_source:find("io_module", 1, true) == nil,
        "controller must not write events")
    assert(module_source:find("transition_mode", 1, true) == nil,
        "controller must not own mode transitions")
    assert(module_source:find('"supply_protected"', 1, true) ~= nil,
        "controller owns the protection reason")
end

print("supply controller tests passed")
