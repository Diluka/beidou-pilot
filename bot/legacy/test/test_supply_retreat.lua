package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
package.loaded["legacy.lib.supply_retreat"] = nil
local retreat_module = require("legacy.lib.supply_retreat")

local function check_equals(actual, expected, label)
    assert(actual == expected, label .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
end

-- 1) manual 撤退现场变化：只有 reason=manual 才受约束，观察不完整或角色/地图/
-- 场景代次任一变化都判定为现场已变。
local manual_cases = {
    {
        name = "manual scene unchanged",
        retreat = {reason = "manual", goal = 2, generation = 5, character_id = 7},
        observed = true, world = {map_id = 2, scene_generation = 5}, character = {id = 7},
        expected = false,
    },
    {
        name = "manual observation missing",
        retreat = {reason = "manual", goal = 2, generation = 5, character_id = 7},
        observed = false, world = {map_id = 2, scene_generation = 5}, character = {id = 7},
        expected = true,
    },
    {
        name = "manual map changed",
        retreat = {reason = "manual", goal = 2, generation = 5, character_id = 7},
        observed = true, world = {map_id = 3, scene_generation = 5}, character = {id = 7},
        expected = true,
    },
    {
        name = "manual scene generation changed",
        retreat = {reason = "manual", goal = 2, generation = 5, character_id = 7},
        observed = true, world = {map_id = 2, scene_generation = 6}, character = {id = 7},
        expected = true,
    },
    {
        name = "manual character changed",
        retreat = {reason = "manual", goal = 2, generation = 5, character_id = 7},
        observed = true, world = {map_id = 2, scene_generation = 5}, character = {id = 8},
        expected = true,
    },
    {
        name = "manual character identity unknown",
        retreat = {reason = "manual", goal = 2, generation = 5, character_id = 7},
        observed = true, world = {map_id = 2, scene_generation = 5}, character = {},
        expected = true,
    },
    {
        name = "low retreat ignores manual scene check",
        retreat = {reason = "low", goal = 2, generation = 5, character_id = 7},
        observed = false, world = {map_id = 3, scene_generation = 6}, character = {id = 8},
        expected = false,
    },
    {
        name = "command retreat ignores manual scene check",
        retreat = {reason = "command", goal = 2, generation = 5, character_id = 7},
        observed = true, world = {map_id = 3, scene_generation = 6}, character = {id = 8},
        expected = false,
    },
}
for _, case in ipairs(manual_cases) do
    check_equals(retreat_module.manual_scene_changed(case.retreat, case.observed, case.world, case.character),
        case.expected, case.name)
end

-- 2) 可观察判定与等待观察原因：观察缺失优先于地形；到达目标图、持有回城卷
-- 或地形可用都足以继续行动；at_goal 只反映当前地图是否等于撤退目标。
local observe_cases = {
    {
        name = "world unavailable", observed = false,
        world = {map_id = 2}, goal = 2, scroll = nil, terrain = "available",
        expected = false, reason = "world_unavailable", at_goal = true,
    },
    {
        name = "at goal", observed = true,
        world = {map_id = 2}, goal = 2, scroll = false, terrain = nil,
        expected = true, reason = nil, at_goal = true,
    },
    {
        name = "scroll available", observed = true,
        world = {map_id = 1}, goal = 2, scroll = {phase = "settle"}, terrain = nil,
        expected = true, reason = nil, at_goal = false,
    },
    {
        name = "terrain available", observed = true,
        world = {map_id = 1}, goal = 2, scroll = false, terrain = "available",
        expected = true, reason = nil, at_goal = false,
    },
    {
        name = "terrain unavailable", observed = true,
        world = {map_id = 1}, goal = 2, scroll = false, terrain = "unavailable",
        expected = false, reason = "terrain_unavailable", at_goal = false,
    },
    {
        name = "terrain unknown", observed = true,
        world = {map_id = 1}, goal = 2, scroll = false, terrain = nil,
        expected = false, reason = "terrain_unavailable", at_goal = false,
    },
}
for _, case in ipairs(observe_cases) do
    local can_observe, reason, at_goal = retreat_module.can_observe(case.observed, case.world, case.goal,
        case.scroll, case.terrain)
    check_equals(can_observe, case.expected, case.name .. " (can_observe)")
    check_equals(reason, case.reason, case.name .. " (waiting reason)")
    check_equals(at_goal, case.at_goal, case.name .. " (at_goal)")
end

-- 3) 回城卷结果分类：requested 与状态分类分开返回，主控按原顺序先处理首次
-- 请求事件；done 只有在目标图且 pre-travel 场景代次相对卷轴受理代次已变化时
-- 才确认到达，否则 destination_unconfirmed；failed 的失败原因保持
-- return_scroll_<reason>；running 标志保留提前返回顺序。
local scroll_cases = {
    {
        name = "requested", args = {"running", "requested", 1, 2, 5, 4},
        outcome = nil, failure = nil, running = true, requested = true,
    },
    {
        name = "requested with done status", args = {"done", "requested", 2, 2, 5, 4},
        outcome = "arrive", failure = nil, running = false, requested = true,
    },
    {
        name = "fallback", args = {"fallback", "inventory_changed", 1, 2, 5, 4},
        outcome = "fallback", failure = nil, running = false, requested = false,
    },
    {
        name = "confirmed arrival", args = {"done", nil, 2, 2, 5, 4},
        outcome = "arrive", failure = nil, running = false, requested = false,
    },
    {
        name = "same generation is unconfirmed", args = {"done", nil, 2, 2, 4, 4},
        outcome = "destination_unconfirmed", failure = "destination_unconfirmed", running = false, requested = false,
    },
    {
        name = "wrong map is unconfirmed", args = {"done", nil, 1, 2, 5, 4},
        outcome = "destination_unconfirmed", failure = "destination_unconfirmed", running = false, requested = false,
    },
    {
        name = "failed keeps reason", args = {"failed", "unexpected_destination", 2, 2, 5, 4},
        outcome = "failed", failure = "return_scroll_unexpected_destination", running = false, requested = false,
    },
    {
        name = "failed without reason", args = {"failed", nil, 2, 2, 5, 4},
        outcome = "failed", failure = "return_scroll_failed", running = false, requested = false,
    },
    {
        name = "running", args = {"running", nil, 2, 2, 5, 4},
        outcome = nil, failure = nil, running = true, requested = false,
    },
    {
        name = "unknown status continues", args = {"unknown", nil, 2, 2, 5, 4},
        outcome = nil, failure = nil, running = false, requested = false,
    },
}
for _, case in ipairs(scroll_cases) do
    local outcome, failure, running, requested = retreat_module.scroll_outcome(table.unpack(case.args))
    check_equals(outcome, case.outcome, case.name .. " (outcome)")
    check_equals(failure, case.failure, case.name .. " (failure)")
    check_equals(running, case.running, case.name .. " (running)")
    check_equals(requested, case.requested, case.name .. " (requested)")
end

-- 4) 撤退 travel 结果分类：done 只在目标图确认到达；done 但不在目标图是
-- destination_unconfirmed；failed 沿用 travel 原因并缺省 travel_failed。
local travel_cases = {
    {
        name = "arrival confirmed", args = {"done", nil, 2, 2},
        outcome = "arrive", failure = nil,
    },
    {
        name = "arrival unconfirmed", args = {"done", nil, 1, 2},
        outcome = "failed", failure = "destination_unconfirmed",
    },
    {
        name = "travel failed with reason", args = {"failed", "blocked", 1, 2},
        outcome = "failed", failure = "blocked",
    },
    {
        name = "travel failed without reason", args = {"failed", nil, 1, 2},
        outcome = "failed", failure = "travel_failed",
    },
    {
        name = "travel running", args = {"running", nil, 1, 2},
        outcome = nil, failure = nil,
    },
}
for _, case in ipairs(travel_cases) do
    local outcome, failure = retreat_module.travel_outcome(table.unpack(case.args))
    check_equals(outcome, case.outcome, case.name .. " (outcome)")
    check_equals(failure, case.failure, case.name .. " (failure)")
end

-- 5) 撤退失败分支：取消/回城卷等待先放键；现场不足按世界或地形缺失等待观察；
-- 现场完整且未让出避险时进入同图避险，defer_idle_refuge 为真时不做动作。
local failure_cases = {
    {
        name = "operator cancelled", args = {{cancelled = true}, false, false, false},
        branch = "release", reason = nil,
    },
    {
        name = "scroll wait releases input", args = {{scroll = {phase = "wait"}}, false, false, true},
        branch = "release", reason = nil,
    },
    {
        name = "world unavailable", args = {{scroll = {phase = "settle"}}, false, false, false},
        branch = "waiting_observation", reason = "world_unavailable",
    },
    {
        name = "terrain unavailable", args = {{}, true, false, false},
        branch = "waiting_observation", reason = "terrain_unavailable",
    },
    {
        name = "local shelter", args = {{}, true, true, false},
        branch = "shelter", reason = nil,
    },
    {
        name = "deferred refuge", args = {{}, true, true, true},
        branch = nil, reason = nil,
    },
}
for _, case in ipairs(failure_cases) do
    local branch, reason = retreat_module.failure_branch(table.unpack(case.args))
    check_equals(branch, case.branch, case.name .. " (branch)")
    check_equals(reason, case.reason, case.name .. " (reason)")
end

-- 6) 同图避险状态映射：running 寻找避险点；到达安全平台/绳为 sheltered；
-- 其余状态与原因保持 holding。
local shelter_cases = {
    {name = "seeking", status = "running", reason = nil, expected = "seeking_refuge"},
    {name = "safe platform", status = "waiting", reason = "safe_platform", expected = "sheltered"},
    {name = "safe rope", status = "waiting", reason = "safe_rope", expected = "sheltered"},
    {name = "holding", status = "waiting", reason = "threat", expected = "holding"},
    {name = "holding without reason", status = "waiting", reason = nil, expected = "holding"},
    {name = "running wins over safe reason", status = "running", reason = "safe_platform",
        expected = "seeking_refuge"},
}
for _, case in ipairs(shelter_cases) do
    check_equals(retreat_module.shelter_status(case.status, case.reason), case.expected, case.name)
end

-- 7) main 接线与边界：决策分类经模块，动作、事件、状态赋值与检查顺序仍留在
-- 主控；回城卷比较必须显式传入本 tick 行动前的 generation。
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find('require("legacy.lib.supply_retreat")', 1, true) ~= nil, "main must require lib.supply_retreat")
    local calls = {
        "supply_retreat.manual_scene_changed(retreat, retreat_observed, world, character)",
        "supply_retreat.can_observe(retreat_observed, world,",
        "supply_retreat.scroll_outcome(status, reason,",
        "supply_retreat.travel_outcome(status, reason, world.map_id, goal)",
        "supply_retreat.failure_branch(retreat, retreat_observed, terrain_ready,",
        "supply_retreat.shelter_status(status, reason)",
    }
    for _, call in ipairs(calls) do
        assert(source:find(call, 1, true) ~= nil, "main must call " .. call)
    end
    assert(source:find("generation, scroll.source_generation", 1, true) ~= nil,
        "scroll outcome must receive the pre-travel generation explicitly")
    assert(source:find("world.scene_generation, scroll.source_generation", 1, true) == nil,
        "scroll outcome must not read the post-step world generation")
    local moved = {
        'retreat.reason == "manual"',
        "local can_observe = retreat_observed and",
        'status == "fallback"',
        'reason == "requested"',
        'reason == "safe_platform" or reason == "safe_rope"',
        "retreat.cancelled or (retreat.scroll and retreat.scroll.phase",
    }
    for _, moved_decision in ipairs(moved) do
        assert(source:find(moved_decision, 1, true) == nil,
            "main must not keep the inline decision " .. moved_decision)
    end

    local kept = {
        "release_movement()",
        "return arrive()",
        "return_scroll.match(world, goal, world.inventory_info, now)",
        "return_scroll.step(scroll, context, world, now)",
        "travel.load_route(retreat.route, true)",
        "travel.retreat_start(legs, route_goal, world.map_id, goal)",
        "travel.step(memory.travel, context, world)",
        "report_retreat_failure(retreat, ",
        "idle.step(context, world, memory.graph, ensure_mover, {refuge_only = true})",
        'retreat.observation_since = retreat.observation_since or now',
        'retreat.status, retreat.protection_reason = "waiting_observation", reason',
        'retreat.status, retreat.protection_reason = "withdrawing", nil',
        'retreat.status, retreat.protection_reason = "waiting_observation", branch_reason',
        "if running then publish(world); return end",
    }
    for _, kept_line in ipairs(kept) do
        assert(source:find(kept_line, 1, true) ~= nil, "main must keep " .. kept_line)
    end

    local module_file = assert(io.open("bot/legacy/lib/supply_retreat.lua", "r"))
    local module_source = module_file:read("*a")
    module_file:close()
    assert(module_source:find("player.", 1, true) == nil, "retreat decisions must not dispatch player input")
    assert(module_source:find('require("main")', 1, true) == nil, "retreat decisions must not require main")
    assert(module_source:find("io_module", 1, true) == nil, "retreat decisions must not write events")
    assert(module_source:find("memory.", 1, true) == nil, "retreat decisions must not touch bot memory")
    assert(module_source:find("transition_mode", 1, true) == nil, "retreat decisions must not own mode transitions")
end

print("supply retreat tests passed")
