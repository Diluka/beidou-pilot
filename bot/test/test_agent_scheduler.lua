package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local scheduler = require("lib.agent.scheduler")
local protocol = require("lib.agent.protocol")
local navigate = require("lib.agent.navigate_handler")
local attack = require("lib.agent.attack_handler")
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

-- 内核不依赖狩猎现场：用同样占用 move 和 skill 的双任务导航验证挂起与重新拆解。
local pool = scheduler.new({ handlers = { navigate = navigate }, session_id = "session" })
local published, events, results, inbox = {}, {}, {}, {}
local env = {
    now = 1,
    read = function() end,
    publish = function(topic, value) published[topic] = value end,
    event = function(topic, value)
        if topic == protocol.GOAL_RESULT_TOPIC then results[#results + 1] = value end
        if topic == protocol.GOAL_STATE_TOPIC then events[#events + 1] = value end
    end,
    poll = function()
        local batch = { events = inbox }
        inbox = {}
        return batch
    end,
}
local original = { kind = "navigate", request_id = "first", target = { x = 10, y = 20, avoid_damage = true } }
local id = assert(scheduler.submit_goal(pool, original, env.now))
assert(scheduler.step(pool, env))
local old = pool.goals[id].tasks
local owners = pool.slots.owners
assert(owners.move == old[1] and owners.skill == old[2])
assert(scheduler.suspend_goal(pool, id, env) == id)
assert(not next(owners) and events[1].state == "suspended" and events[1].goal_id == id)
for i, role in ipairs({ "movement", "combat" }) do
    local control = published[protocol.control_topic(role)]
    assert(control.task_id == old[i] and control.action == "cancel")
    assert(pool.tasks[old[i]].state == "suspended")
end

-- 挂起不消耗等槽或失联时间；过期结果在挂起时和恢复后都不能结束目标。
local late = { topic = protocol.result_topic("movement"), value = { task_id = old[1], status = "arrived" } }
inbox, env.now = { late }, 60
assert(scheduler.step(pool, env))
assert(#results == 0 and scheduler.goal_status(pool, id).state == "suspended" and not next(owners))
local temporary = assert(scheduler.submit_goal(pool, { kind = "navigate", target = { x = 5, y = 6 } }, env.now))
assert(scheduler.step(pool, env))
local temp_move = pool.goals[temporary].tasks[1]
assert(owners.move == temp_move)
local latest = { kind = "navigate", request_id = "second", target = { x = 80, y = 40, avoid_damage = true } }
assert(scheduler.resume_goal(pool, id, latest, env) == id)
local fresh = pool.goals[id].tasks
assert(#pool.task_order == 3 and pool.task_order[1] == temp_move)
assert(not pool.tasks[old[1]] and not pool.tasks[old[2]] and fresh[1] ~= old[1] and fresh[2] ~= old[2])
assert(pool.tasks[fresh[1]].state == "pending" and pool.tasks[fresh[1]].params.x == 80)
assert(events[2].state == "active" and events[2].request_id == "second" and events[2].goal_id == id)
assert(scheduler.step(pool, env))
assert(owners.move == temp_move and owners.skill == fresh[2] and pool.tasks[fresh[1]].state == "pending")
scheduler.cancel_goal(pool, temporary, env.now)
assert(scheduler.step(pool, env))
assert(owners.move == fresh[1] and owners.skill == fresh[2])
inbox = { late }
assert(scheduler.step(pool, env))
assert(#results == 1 and results[1].goal_id == temporary and scheduler.goal_status(pool, id).state == "active")

-- 分段号不变也分配新任务；尚未取槽就再次挂起、取消，不能被后续恢复唤醒。
assert(scheduler.suspend_goal(pool, id, env))
assert(scheduler.resume_goal(pool, id, latest, env) == id)
local pending = pool.goals[id].tasks
assert(pending[1] ~= fresh[1] and pending[2] ~= fresh[2])
assert(scheduler.suspend_goal(pool, id, env))
scheduler.cancel_goal(pool, id, env.now)
assert(not scheduler.resume_goal(pool, id, latest, env))
assert(scheduler.step(pool, env))
assert(#results == 2 and results[2].goal_id == id and results[2].state == "cancelled")
assert(not next(owners) and not next(pool.tasks))

-- 数字更小的先取，同级按到达顺序；无冲突的攻击同时运行，独占导航不会被强停。
local queue = scheduler.new({ handlers = { navigate = navigate, attack = attack }, config = { executor_stale_ms = 30000 } })
local function move(priority, preemptible, can_preempt, escort)
    return assert(scheduler.submit_goal(queue, {
        kind = "navigate", target = { x = 10, y = 20, avoid_damage = escort }, priority = priority,
        preemptible = preemptible, can_preempt = can_preempt,
    }, env.now))
end
local function owner(slot)
    local task = queue.tasks[queue.slots.owners[slot]]
    return task and task.goal_id
end
local low = move(100, true)
local early, later = move(10), move(10)
local fight = assert(scheduler.submit_goal(queue, { kind = "attack", directive = { mode = "area_continuous" } }, env.now))
assert(scheduler.step(queue, env))
assert(owner("move") == early and owner("skill") == fight)
local urgent = move(1, false, true)
assert(scheduler.step(queue, env))
assert(owner("move") == early and owner("skill") == fight)
scheduler.cancel_goal(queue, early, env.now)
assert(scheduler.step(queue, env) and owner("move") == urgent)
scheduler.cancel_goal(queue, urgent, env.now)
assert(scheduler.step(queue, env) and owner("move") == later)
local short = move(20)
env.now = env.now + 10
assert(scheduler.step(queue, env) and owner("move") == later)
assert(queue.goals[low].state == "active" and queue.goals[short].state == "failed")
scheduler.cancel_goal(queue, fight, env.now)
scheduler.cancel_goal(queue, later, env.now)
assert(scheduler.step(queue, env) and owner("move") == low)
scheduler.cancel_goal(queue, low, env.now)

-- 只有获得授权且严格更高的目标才能抢占。抢占整组释放，恢复保留同级的原顺序。
local persistent = move(100, true, false, true)
local before = queue.goals[persistent].tasks
assert(scheduler.step(queue, env) and owner("move") == persistent and owner("skill") == persistent)
local peer, unauthorized = move(100, true, true), move(5)
assert(scheduler.step(queue, env) and owner("move") == persistent)
scheduler.cancel_goal(queue, unauthorized, env.now)
local interrupt = move(10, false, true)
assert(scheduler.step(queue, env) and owner("move") == interrupt and not owner("skill"))
assert(queue.goals[persistent].state == "suspended" and queue.goals[persistent].preempted_by == interrupt)
local count = #results
env.now = env.now + 10
assert(scheduler.step(queue, env) and owner("move") == interrupt and #results == count)
scheduler.cancel_goal(queue, interrupt, env.now)
assert(scheduler.step(queue, env) and #results == count + 1 and results[#results].goal_id == interrupt)
assert(owner("move") == persistent and owner("skill") == persistent)
local after = queue.goals[persistent].tasks
assert(before[1] ~= after[1] and before[2] ~= after[2])
inbox = { { topic = protocol.result_topic("movement"), value = { task_id = before[1], status = "arrived" } } }
assert(scheduler.step(queue, env) and owner("move") == persistent)

-- 抢占期间主控改为显式暂停，槽释放后只能唤醒其它目标；撤销后不再恢复。
local next_interrupt = move(10, false, true)
assert(scheduler.step(queue, env) and owner("move") == next_interrupt)
assert(scheduler.suspend_goal(queue, persistent, env))
scheduler.cancel_goal(queue, next_interrupt, env.now)
assert(scheduler.step(queue, env) and owner("move") == peer)
scheduler.cancel_goal(queue, peer, env.now)
assert(scheduler.step(queue, env) and not owner("move"))
assert(scheduler.goal_status(queue, persistent).state == "suspended")
scheduler.cancel_goal(queue, persistent, env.now)
assert(scheduler.step(queue, env) and not next(queue.tasks))

-- 原护航已经结束，重新拆解仍然需要技能槽。独立战斗结束前不能只唤醒移动。
local escorted = move(100, true, false, true)
local original_pair = queue.goals[escorted].tasks
assert(scheduler.step(queue, env) and owner("move") == escorted and owner("skill") == escorted)
inbox = { { topic = protocol.result_topic("combat"), value = { task_id = original_pair[2], status = "cleared" } } }
local independent = assert(scheduler.submit_goal(queue, {
    kind = "attack", directive = { mode = "area_continuous" },
}, env.now))
assert(scheduler.step(queue, env) and owner("move") == escorted and owner("skill") == independent)
local emergency = move(10, false, true)
assert(scheduler.step(queue, env) and owner("move") == emergency)
scheduler.cancel_goal(queue, emergency, env.now)
assert(scheduler.step(queue, env) and not owner("move") and owner("skill") == independent)
assert(queue.goals[escorted].state == "suspended")
local resumed_pair = queue.goals[escorted].tasks
assert(original_pair[1] ~= resumed_pair[1] and original_pair[2] ~= resumed_pair[2])
env.now = env.now + 10
assert(scheduler.step(queue, env) and not owner("move") and owner("skill") == independent)
scheduler.cancel_goal(queue, independent, env.now)
assert(scheduler.step(queue, env) and owner("move") == escorted and owner("skill") == escorted)
assert(queue.slots.owners.move == resumed_pair[1] and queue.slots.owners.skill == resumed_pair[2])
print("agent scheduler tests passed")
