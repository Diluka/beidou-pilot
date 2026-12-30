package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local scheduler = require("lib.agent.scheduler")
local navigate = require("lib.agent.navigate_handler")
local state = scheduler.new({ handlers = { navigate = navigate } })

-- 提交只拆任务；在实际分配槽之前取消，应同时撤回两项待办，不影响另一个目标。
local first = assert(scheduler.submit_goal(state, {
    kind = "navigate",
    target = { kind = "point", x = 60, y = 100, avoid_damage = true, combat_skill_id = 4001002, combat_proximity_range = 90 },
}, 0))
local second = assert(scheduler.submit_goal(state, { kind = "navigate", target = { kind = "point", x = 10, y = 20 } }, 0))
local pair, single = state.goals[first].tasks, state.goals[second].tasks
assert(#pair == 2 and #single == 1)
local movement, combat = state.tasks[pair[1]], state.tasks[pair[2]]
assert(movement.executor == "movement" and movement.slots[1] == "move")
assert(combat.executor == "combat" and combat.slots[1] == "skill")
assert(combat.params.mode == "area_continuous" and combat.params.skill_id == 4001002 and combat.params.proximity_range == 90)
assert(not navigate.on_result(state.goals[first], combat, { status = "failed", reason = "need_escape" }))
assert(navigate.on_result(state.goals[first], movement, { status = "arrived" }).status == "done")
scheduler.cancel_goal(state, first, 1)
assert(not state.tasks[movement.id] and not state.tasks[combat.id])
assert(state.tasks[single[1]].executor == "movement" and scheduler.goal_status(state, second).state == "active")
print("agent scheduler tests passed")
