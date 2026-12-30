package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local commands, receipts, facts, published, starts = {}, {}, {}, {}, 0
local results = {}
local feed
local can_write_result = false
local mailbox = require("lib.io")
package.loaded["lib.io"] = {
    encode = mailbox.encode,
    array = mailbox.array,
    event = function() end,
    poll = function() local result = commands; commands = {}; return result end,
    publish = function() return true end,
    event = function(_, name, data) if name == "agent/feed" then feed=data end end,
    move_result = function(_, id, reason)
        if not can_write_result then return false end
        results[id] = reason or "ok"
        return true
    end,
}
package.loaded["lib.receipts"] = {offer = function(_, command) receipts[#receipts + 1] = command end}
local actor = {id = 42, x = 1, y = 2, job = 212, level = 150, hp = 90, max_hp = 100, mp = 40, skills_complete = true,
    skills = {
        ["4001334"] = {level = 3, name = "二连击", resource = {damage = 102, mpCon = 8, attackCount = 2}},
        ["4101004"] = {level = 20, name = "轻功", resource = {mpCon = 30}},
        ["2001005"] = {level = 20, name = "魔法双击", resource = {mad = 40, mpCon = 20, attackCount = 2}},
        ["2111002"] = {level = 1, name = "末日烈焰", resource = {mad = 60, mpCon = 21, mobCount = 6}},
    }}
local mobs = {
    {object_id = 7, template_id = 100100, name = "蜗牛", x = 15, y = 25, active = true, hp_percent = 50},
    {object_id = 8, template_id = 100100, x = 50, y = 25, active = true},
    {object_id = 8, template_id = 100100, x = 50, y = 25, active = true},
    {object_id = 9, template_id = 100101, x = 19, y = 25, hp_percent = 0},
    {object_id = 10, template_id = 100101, x = 17, y = 25, active = false},
    {object_id = 11, template_id = 100102, name = '动态"怪', x = 60, y = 25, active = true},
    {object_id = 12, x = 80, y = 25, active = true},
}
package.loaded["lib.world"] = {observe = function()
    return {ready = true, map_id = 1, scene_generation = 1, monsters_complete = true,
        mobs = mobs,
        character = actor}
end}
package.loaded["lib.terrain"] = {
    build = function() return {platforms = {{left = 0, right = 10, segments = {0, 2}}}} end,
    portal_stands = function() return {{x = 5, index = 1, score = 0}} end,
}
local manager = require("lib.agent.manager")
-- quick supply 只接受唯一主控，带执行体标记的会话会被过滤掉。
for _, marker in ipairs({"lib.agent.scheduler", "lib.movement.executor", "lib.combat.executor"}) do
    assert(not package.loaded[marker], "主控加载了执行体标记：" .. marker)
end
local context = {
    state = {bot_root = "tmp/bot-test-build"},
    tick = {time = 1, script_id = "main", session_status = function() return {status = "running"} end},
    plugin_root = "bot", plugin_package_root = "bot",
    plugins = {start = function(id) starts = starts + 1; return id end},
    events = {publish = function() end},
    shared = {
        publish = function(topic, value) published[topic] = value end,
        read = function(topic) return facts[topic] end,
    },
    scene = {terrain = {navigation = {}, monster_spawns = {
        {template_id = 100101, name = "蓝蜗牛"}, {template_id = 100101}, {template_id = 100100},
        {template_id = 100103}, {template_id = 0}, {},
    }, portals = {
        {index = 1, name = "east", x = 5, y = 6, target_name = "城镇"},
    }}},
    game = {scene = {npcs = {{name = 'A\n"B', x = 2, y = 3}}, players = {}}},
}
local state = manager.new()
local config = assert(io.open(context.state.bot_root .. "/config.conf", "w"))
config:write("target_job=212\n")
config:close()
commands = {{id = "bad", kind = "move", _ok = false, _reason = "expired"},
    {id = "good", kind = "move", move_kind = "npc", target = 'A\n"B', _ok = true}}
assert(manager.step(context, state))
assert(starts == 3 and #receipts == 2 and receipts[1]._ok == false)
assert(published["agent.goal.request"].request_id == "good")
assert(published["agent.goal.request"].target_kind == "point")
local function read_targets()
    local file = assert(io.open("tmp/bot-test-build/targets.json"))
    local text = file:read("*a")
    file:close()
    return text
end
local text = read_targets()
assert(text:find('A\\n\\"B', 1, true))
assert(text:find('"mobs"', 1, true) and text:find('"object_id":7', 1, true),
    "targets should publish current monsters for web combat selection")
assert(text:find('"mob_filter_supported":true', 1, true) and text:match('"object_id":7[^}]*"template_id":100100'))
assert(#state.targets.mobs == 4 and not state.targets.mobs[4].template_id)
assert(text:find('"mob_types":[{"count":2,"name":"蜗牛","template_id":100100},'
    .. '{"count":0,"name":"蓝蜗牛","template_id":100101},'
    .. '{"count":1,"name":"动态\\"怪","template_id":100102},{"count":0,"template_id":100103}]', 1, true))
assert(text:find('"portals"', 1, true) and text:find('"name":"east"', 1, true),
    "targets should publish current map portals for web move selection")
assert(text:find('"skills"', 1, true) and text:find('"id":4001334', 1, true)
    and text:find("二连击", 1, true), "targets should publish attack skills for web skill selection")
assert(not text:find('"id":4101004', 1, true), "buff skills must not be offered as attack skills")
assert(text:find('"hunt_loadout_supported":true', 1, true) and text:find('"auto_area_skill_id":2111002', 1, true))
assert(text:match('"id":2001005[^}]*"kind":"single"') and text:match('"id":2111002[^}]*"kind":"area"'))
facts["agent.goal.status"] = {value = {request_id = "good", state = "done"}}
manager.step(context, state)
assert(state.pending_moves.good and not results.good)
can_write_result = true
manager.step(context, state)
assert(results.good == "ok" and not state.pending_moves.good)
assert(published["agent.goal.request"].kind == "idle", "completed movement returns to idle")
context.tick.time = 3
context.game.scene.npcs[1].x = 9
commands = {{id = "next", kind = "move", move_kind = "npc", target = 'A\n"B', _ok = true}}
manager.step(context, state)
assert(published["agent.goal.request"].x == 9)
commands = {{id = "new", kind = "move", move_kind = "npc", target = 'A\n"B', _ok = true}}
manager.step(context, state)
assert(results.next == "superseded")
-- combat 快捷指令：manager 转成 combat Goal 请求，并在终态写回执。
commands = {{id = "fight", kind = "combat", mode = "area_continuous", _ok = true,
    region_left = "10", region_top = "20", region_right = "30", region_bottom = "40",
    skill_id = "4001002", proximity_range = "90"}}
manager.step(context, state)
local fight = published["agent.goal.request"]
assert(fight.request_id == "fight" and fight.kind == "combat" and fight.mode == "area_continuous")
assert(fight.region_left == 10 and fight.region_right == 30 and fight.skill_id == 4001002)
assert(fight.range_policy == "proximity" and fight.proximity_range == 90)
assert(fight.map_id == 1, "combat must bind the goal to the observed map")
assert(state.pending_moves.fight, "combat request should track a pending result")
facts["agent.goal.status"] = {value = {request_id = "fight", state = "done"}}
manager.step(context, state)
assert(results.fight == "ok" and not state.pending_moves.fight, "combat completion should write a quick result")

-- 覆盖最大 CSV、真实请求 → 调度器 → 两类 Handler → 扁平执行器任务，核对 1024 字节限制。
local full_ids = {}
for i = 1, 32 do full_ids[i] = 2147483648 - i end
local maximum = table.concat(full_ids, ",")
assert(#maximum == 351)
local schedule = setmetatable({}, {__index = _G})
assert(loadfile("bot/agent_scheduler.lua", "t", schedule))()
local protocol = require("lib.agent.protocol")
local function assert_scheduled(request, expected)
    local sent = {}
    local parent = ("d"):rep(32)
    local workers = {scheduler = ("a"):rep(32), movement = ("b"):rep(32), combat = ("c"):rep(32)}
    assert(protocol.flat(request) and #mailbox.encode(request) <= 1024)
    assert(schedule.main({
        state = {controller = parent}, tick = {time = 30, script_id = workers.scheduler},
        shared = {
            read = function(topic)
                if topic == "agent.goal.request" then return {value = request, session_id = parent} end
                if topic == protocol.WORKERS_TOPIC then return {value = workers, session_id = parent} end
            end,
            publish = function(topic, value)
                assert(protocol.flat(value) and #mailbox.encode(value) <= 1024, topic)
                sent[topic] = value
                return true
            end,
        },
        events = {publish = function() return true end, poll = function() return {} end},
    }))
    assert(sent["agent.goal.status"].state == "active")
    local task = sent["agent.task.combat"]
    assert(task.controller == parent and task.worker == workers.combat and task.dispatch == 1)
    assert(task.mob_ids == expected and task.map_id == request.map_id and task.request_id == request.request_id)
    if request.object_ids then
        assert(not task.object_ids and task.mode == "objects")
        local env = {controller = parent, scheduler = workers.scheduler, script_id = workers.combat,
            read = function(topic) if topic == "agent.goal.request" then return {value = request, session_id = parent} end end}
        assert(not protocol.current_task(env, task, "old-scheduler"))
        assert(protocol.current_task(env, task, workers.scheduler).object_ids == request.object_ids)
    end
end
local objects = {}
for i = 1, 58 do objects[i] = 1000000000 + i end
assert_scheduled({kind = "combat", request_id = ("r"):rep(32), command_id = ("r"):rep(32), mode = "objects",
    object_ids = table.concat(objects, ","), map_id = 104040000, selection_epoch = 12000.4567, skill_id = 4001344})
local original_id = mobs[1].template_id
mobs[1].template_id = full_ids[1]
for _, mode in ipairs({"area_single", "area_continuous"}) do
    local id = string.rep(mode == "area_single" and "s" or "c", 32)
    commands = {{id = id, kind = "combat", mode = mode, _ok = true, session_id = "main", character_id = "42",
        map_id = "1", mob_ids = maximum, skill_id = "2001005", hp_floor = "0.3",
        region_left = "10", region_top = "20", region_right = "30", region_bottom = "40"}}
    manager.step(context, state)
    local filtered = published["agent.goal.request"]
    assert(filtered.request_id == id and filtered.mob_ids == maximum and filtered.mode == mode)
    assert_scheduled(filtered, maximum)
    facts["agent.state.combat"] = {value = {request_id = id, phase = "engaged", skill_id = 2001005,
        target_id = 7, attacks = 1, hits = 0}}
    state.targets_at = nil
    manager.step(context, state)
    assert(read_targets():match('"combat":{[^}]*"mob_ids":"' .. maximum .. '"'))
    for _, invalid in ipairs({
        {map_id = "2", mob_ids = maximum, reason = "map_changed"},
        {map_id = "1", mob_ids = "100101", reason = "target_not_found"},
        {map_id = "1", mob_ids = "", reason = "invalid_mob_ids"},
    }) do
        commands = {{id = "wrong-filter", kind = "combat", mode = mode, _ok = true,
            map_id = invalid.map_id, mob_ids = invalid.mob_ids,
            region_left = "10", region_top = "20", region_right = "30", region_bottom = "40"}}
        manager.step(context, state)
        assert(receipts[#receipts]._reason == invalid.reason and state.active_request == filtered)
    end
end
mobs[1].template_id = original_id

-- 区域战斗没有可选目标时明确拒绝，而不是发一个只能等待的 Goal。
local before_reject = #receipts
commands = {{id = "fight-empty", kind = "combat", mode = "area_continuous", _ok = true,
    region_left = "200", region_top = "200", region_right = "210", region_bottom = "210"}}
manager.step(context, state)
assert(#receipts == before_reject + 1 and receipts[#receipts]._ok == false
    and receipts[#receipts]._reason == "target_not_found",
    "combat without a target in region should be rejected with target_not_found")

-- 传送门移动：manager 把 targets.portals 解析成点坐标，而不是要求 targets.conf。
commands = {{id = "portal-move", kind = "move", move_kind = "portal", target = "east", _ok = true}}
manager.step(context, state)
local portal_move = published["agent.goal.request"]
assert(portal_move.request_id == "portal-move" and portal_move.kind == "navigate"
    and portal_move.target_kind == "point" and portal_move.x == 5 and portal_move.y == 6,
    "portal move should resolve to its coordinates")

assert(text:find('"auto_skill_id":2001005', 1, true) and text:find('"character_x":1', 1, true))
commands = {{id = "wrong", kind = "combat", mode = "objects", object_ids = "7", skill_id = "4001344", _ok = true}}
manager.step(context, state)
assert(receipts[#receipts]._reason == "skill_not_learned" and state.active_request == portal_move)
commands = {{id = "auto", kind = "combat", mode = "objects", object_ids = "7", _ok = true}}
manager.step(context, state)
assert(state.active_request.request_id == "auto" and not state.active_request.proximity_range)
local progress = {request_id = "auto", phase = "engaged", skill_id = 2001005, target_id = 7, attacks = 1, hits = 0}
facts["agent.state.combat"] = {value = progress}
context.tick.time = 5
manager.step(context, state)
text = read_targets()
assert(text:find('"combat":{"request_id":"auto","phase":"engaged"', 1, true))
assert(not text:find('"mob_ids"', 1, true), "unrestricted combat should not inherit the previous filter")
progress.request_id = "old"
context.tick.time = 7
manager.step(context, state)
text = read_targets()
assert(not text:find('"combat":', 1, true), "never show the state of a different request")
commands = {{id = "safe", kind = "move", move_kind = "platform", target = "1", avoid_damage = "1", _ok = true}}
manager.step(context, state)
assert(state.active_request.avoid_damage == 1 and state.active_request.map_id == 1)
progress.request_id, progress.phase, progress.reason = "safe", "travelling", "route_clear"
context.tick.time = 9
manager.step(context, state)
text = read_targets()
assert(text:find('"escort":{"request_id":"safe","phase":"travelling"', 1, true)
    and not text:find('"combat":', 1, true), "travel defense must not masquerade as a combat goal")
-- 启动只返回受理，不伪造移动终态。拒绝过期身份不能中断现有目标。
commands = {{id = "wrong-run", kind = "hunt", _ok = true, session_id = "old"}}
manager.step(context, state)
assert(receipts[#receipts]._reason == "session_changed" and state.active_request.request_id == "safe")
commands = {{id = "other-map", kind = "hunt", _ok = true, map_id = "0", mob_ids = "100100"}}
manager.step(context, state)
assert(receipts[#receipts]._reason == "map_changed" and state.active_request.request_id == "safe")
-- 错槽与未学习的显式选择不能抢占已有指令，缺蓝则可受理并等待资源。
for _, bad in ipairs({
    {skill_id = "2111002", reason = "skill_kind_mismatch"},
    {area_skill_id = "2001005", reason = "skill_kind_mismatch"},
    {skill_id = "2001005", area_skill_id = "2321008", reason = "skill_not_learned"},
}) do
    commands = {{id = "invalid", kind = "hunt", _ok = true, skill_id = bad.skill_id, area_skill_id = bad.area_skill_id}}
    manager.step(context, state)
    assert(not receipts[#receipts]._ok and receipts[#receipts]._reason == bad.reason)
    assert(state.active_request.request_id == "safe")
end
commands = {{id = "hunt1", kind = "hunt", _ok = true, source = "cli", session_id = "main", character_id = "42",
    map_id = "1", skill_id = "2001005", hp_floor = "0.4", avoid_damage = "0", mob_ids = "100101,100103"}}
manager.step(context, state)
assert(state.active_request.kind == "hunt" and not state.active_request.avoid_damage and state.active_request.hp_floor == 0.4)
assert(state.active_request.skill_id == 2001005 and not state.active_request.area_skill_id)
assert(state.active_request.mob_ids == "100101,100103", "static spawns with no live mob still allow hunting")
assert(not state.pending_moves.hunt1 and results.safe == "superseded" and receipts[#receipts]._ok)
facts["agent.combat.directive"] = {value = {request_id = "hunt1", phase = "fight", version = 3, combat_id = "t7"}}
local report = {task_id = "t7", request_id = "hunt1", hunt_version = 2, target_id = 77,
    tactic = "cross_platform", skill_id = 2001005, hits = 1, attacks = 2}
facts["agent.state.combat"] = {value = report}
context.tick.time = 11
manager.step(context, state)
assert(state.hunt.phase == "fight" and state.hunt.target_id == 0 and not state.hunt.tactic)
report.hunt_version, context.tick.time = 3, 12
manager.step(context, state)
assert(state.hunt.target_id == 77 and read_targets():find('"tactic":"cross_platform"', 1, true))
assert(read_targets():match('"hunt":{[^}]*"mob_ids":"100101,100103"'))
facts["agent.combat.directive"].value.version, context.tick.time = 4, 13
manager.step(context, state)
assert(not state.hunt.tactic and state.hunt.target_id == 0, "a previous tactic must not leak into the next field")
facts["agent.goal.status"] = {value = {request_id = "hunt1", state = "failed", reason = "hp_floor"}}
manager.step(context, state)
assert(not state.active_request and state.hunt.phase == "stopped" and state.hunt.reason == "hp_floor")
actor.mp = 5
commands = {{id = "only-area", kind = "hunt", area_skill_id = "2111002", _ok = true}}
manager.step(context, state)
local area = published["agent.goal.request"]
assert(receipts[#receipts]._ok and area.request_id == "only-area" and area.area_skill_id == 2111002 and not area.skill_id)
actor.mp = 20
commands = {{id = string.rep("b",32), kind = "hunt", skill_id = "2001005", area_skill_id = "2111002",
    mob_ids = maximum, map_id = "1", _ok = true}}
manager.step(context, state)
local pair = published["agent.goal.request"]
assert(receipts[#receipts]._ok and pair.skill_id == 2001005 and pair.area_skill_id == 2111002)
assert_scheduled(pair, maximum)
-- 用转职和领奖的真实收据做往返。宿主唤醒文件不携带模板，恢复依靠原主控快照。
do
    local root = context.state.bot_root .. "/mob-resume"
    assert(os.execute("mkdir -p " .. root))
    local cfg = assert(io.open(root .. "/config.conf", "w"))
    cfg:write("target_job=212\n"); cfg:close()
    local handoff = require("lib.agent.handoff")
    local world = require("lib.world").observe(context)
    local session = string.rep("f", 32)
    local ctx = {tick={script_id=session}, state={bot_root=root}}
    for kind, module in pairs({advance="lib.agent.profession", reward="lib.agent.rewards"}) do
        local service = require(module)
        local plan = assert(service.start(ctx, world))
        local wake = assert(handoff.publish(ctx, state, world, kind, plan,
            {reward="daily", history={day=1,character_id=actor.id,online={}}}))
        assert(not wake.active_request and not wake.hunt)
        ctx[kind .. "_resume"] = {session=session, status="confirmed"}
        local restored = assert(service.start(ctx, world))
        assert(restored.resume.mob_ids == maximum and restored.hunt.mob_ids == maximum)
        assert(restored.resume.area_skill_id == 2111002 and restored.resume.skill_id == 2001005)
        assert(os.remove(root .. "/" .. kind .. ".request"))
        assert(os.remove(kind == "advance" and plan.path or root .. "/reward-state.lua"))
    end
    assert(os.remove(root .. "/config.conf"))
end
text = read_targets()
assert(text:find('"auto_skill_id":2001005', 1, true) and not text:find('"auto_area_skill_id"', 1, true))
assert(text:match('"id":2111002[^}]*"unavailable_reason":"mp_insufficient"'))
actor.mp = 40
local original_skills = actor.skills
actor.skills = {["2111002"] = actor.skills["2111002"]}
commands = {{id = "hunt2", kind = "hunt", source = "host", _ok = true}}
manager.step(context, state)
assert(state.active_request.avoid_damage and state.active_request.hp_floor == 0.3)
assert(not state.active_request.skill_id and not state.active_request.area_skill_id, "automatic slots stay automatic")
assert(not state.hunt.mob_ids and not state.active_request.mob_ids)
text = read_targets()
assert(text:find('"auto_area_skill_id":2111002', 1, true) and not text:find('"auto_skill_id"', 1, true))
assert(text:find('"combat_unavailable":', 1, true), "an area skill must not enable single-target combat")
actor.skills = original_skills
commands = {{id = "stop", kind = "stop", _ok = true}}
manager.step(context, state)
assert(not state.active_request and state.hunt.reason == "cancelled" and published["agent.goal.cancel"].request_id == "hunt2")
local idle = published["agent.goal.request"]
assert(idle.kind == "idle" and idle.epoch == "stop")
commands = {{id = "query", kind = "status", _ok = true}}
manager.step(context, state)
assert(published["agent.goal.request"].epoch == idle.epoch)
commands = {{id = "again", kind = "stay", _ok = true}}
manager.step(context, state)
assert(published["agent.goal.request"].epoch == "again", "stop while idle restarts the delay")

local worker = require("lib.agent.maintenance")
local original = worker.step
-- 定向停止必须匹配当前角色、会话和活动目标，不能抢占新指令。
do
    local a, b = ("a"):rep(32), ("b"):rep(32)
    local function stop(id, session, character)
        return {kind = "stop", id = "guard", if_request_id = id, session_id = session or "main",
            character_id = character or "42", created_ms = 10, _ok = true}
    end
    local function move(id)
        return {id = id, kind = "move", move_kind = "platform", target = "1", _ok = true, created_ms = 2}
    end
    local guarded = manager.new()
    commands = {move(a)}
    manager.step(context, guarded)
    for _, command in ipairs({stop(b), stop(a, "other"), stop(a, "main", "8")}) do
        commands = {command}
        manager.step(context, guarded)
        assert(command._reason == "target_changed" and guarded.active_request.request_id == a)
    end
    -- 两种收件顺序都必须让新目标生效，即使停止的时间戳更新且旧目标仍活动。
    local first, last = stop(a), stop(b)
    commands = {first, move(b)}
    manager.step(context, guarded)
    assert(first._reason == "target_changed" and guarded.active_request.request_id == b)
    commands = {move(a), last}
    manager.step(context, guarded)
    assert(last._reason == "target_changed" and guarded.active_request.request_id == a)
    commands = {stop(a)}
    manager.step(context, guarded)
    assert(not guarded.active_request and results[a] == "cancelled" and receipts[#receipts]._ok)
    commands = {move(b)}
    manager.step(context, guarded)
    facts["agent.goal.status"] = {value = {request_id = b, state = "done"}}
    commands = {stop(b)}
    manager.step(context, guarded)
    assert(receipts[#receipts]._reason == "target_changed" and results[b] == "ok")
    facts["agent.goal.status"] = nil
    commands = {{id = b, kind = "combat", mode = "area_continuous", _ok = true,
        region_left = "10", region_top = "20", region_right = "30", region_bottom = "40",
        skill_id = "4001002", proximity_range = "90"}}
    manager.step(context, guarded)
    assert(guarded.active_request.kind == "combat")
    commands = {stop(b)}
    manager.step(context, guarded)
    assert(not guarded.active_request and results[b] == "cancelled" and receipts[#receipts]._ok)
    -- 补给后调度请求号与外部作业号不同，旧内部号不能取消新段；外部作业仍能取消。
    guarded.active_request = {kind = "combat", mode = "area_continuous", request_id = "new-leg", command_id = b}
    guarded.pending_moves["new-leg"] = {command_id = b}
    results[b] = nil
    commands = {stop(b)}
    manager.step(context, guarded)
    assert(not guarded.active_request and results[b] == "cancelled" and receipts[#receipts]._ok)
    assert(published["agent.goal.cancel"].request_id == "new-leg")
    commands = {{id = a, kind = "hunt", _ok = true}}
    manager.step(context, guarded)
    commands = {stop(a)}
    manager.step(context, guarded)
    assert(guarded.hunt.reason == "cancelled" and not guarded.active_request and receipts[#receipts]._ok)

    worker.step = function() end
    guarded.maintenance = worker.new(context)
    guarded.maintenance.job = {kind = "supply", id = b, previous = {kind = "combat", request_id = a}}
    for _, id in ipairs({a, b}) do
        commands = {stop(id)}
        manager.step(context, guarded)
        assert(receipts[#receipts]._reason == "target_changed" and guarded.maintenance.job.previous.request_id == a)
    end
    guarded.maintenance.job = {kind = "move", id = b}
    guarded.active_request = {kind = "navigate", maintenance = true, request_id = "leg", command_id = b}
    results[b] = nil
    commands = {stop(b)}
    manager.step(context, guarded)
    assert(not guarded.maintenance.job and not guarded.active_request and results[b] == "cancelled")
    assert(published["agent.goal.cancel"].request_id == "leg" and receipts[#receipts]._ok)
    worker.step = original
end

-- 自动补给结束后，即便没有更换主控，也不能重用已取消的内部请求。
local current = manager.new()
current.active_request = {kind="combat",request_id="old-fight",command_id="external-id",mode="area_continuous",
    mob_ids=maximum,map_id=101000000}
current.pending_moves["old-fight"] = {}
current.maintenance = worker.new(context)
current.maintenance.catalog = {shops={{map_id=101000000}}}
context.tick.script_id = string.rep("b",32)
context.game.world = {map_id=101000000}
worker.step = function() return {kind="start_supply"} end
manager.step(context,current)
assert(current.active_request==nil and current.maintenance.job.previous.request_id=="old-fight")
assert(published["agent.goal.request"].kind=="maintenance", "waiting for the shop route is not idle")
worker.step = function(self)
    local previous=self.job.previous
    self.job=nil
    return {kind="finish",ok=true,previous=previous}
end
manager.step(context,current)
local resumed=current.active_request.request_id
assert(resumed~="old-fight" and current.active_request.mob_ids==maximum)
worker.step = function() end
facts["agent.goal.status"]={value={request_id="old-fight",state="cancelled"}}
manager.step(context,current)
assert(current.active_request.request_id==resumed and not results["external-id"])
facts["agent.goal.status"]={value={request_id=resumed,state="done"}}
manager.step(context,current)
assert(results["external-id"]=="ok")
-- 狩猎的旧场景已经失效，回原图后应重建狩猎，不写成移动回执。
context.game.character = {id=42,hp=50,max_hp=100}
current.active_request = {kind="hunt",request_id="old-hunt",character_id=42,map_id=101000000,
    scene_generation=1,hp_floor=0.3,avoid_damage=true,skill_id=2001005,area_skill_id=2111002,mob_ids=maximum}
current.hunt = {request_id="old-hunt",phase="starting"}
worker.step = function(_,_,_,busy) assert(not busy); return {kind="start_supply"} end
manager.step(context,current)
assert(current.hunt.phase=="stopped" and not current.active_request)
context.game.world.scene_generation=3
worker.step = function(self)
    local previous=self.job.previous
    self.job=nil
    return {kind="finish",ok=true,previous=previous}
end
manager.step(context,current)
assert(current.hunt.request_id~="old-hunt" and current.active_request.request_id==current.hunt.request_id)
assert(current.active_request.scene_generation==3 and not current.pending_moves[current.hunt.request_id])
assert(current.active_request.skill_id==2001005 and current.active_request.area_skill_id==2111002)
assert(current.active_request.mob_ids==maximum and current.hunt.mob_ids==maximum)
worker.step = original

-- 喂食借用物品槽，狩猎请求和子会话继续运行。
local hunt, cancel, started = current.active_request, published["agent.goal.cancel"], starts
current.maintenance=worker.new(context)
current.maintenance.catalog=require("lib.supply.plan").compile({shops={},food_id=2120000,items={}})
current.maintenance.pet.done=true
context.game.world.ready=true
local pet={item_id=5000001,slot=1,instance="4",active=true,fullness=62}
context.game.character.status="ok"
context.game.character.pet_care={character_id=42,generation=1,inventory_complete=true,active_count=1,pets={pet}}
local food={inventory_type=2,item_id=2120000,slot=1,quantity=5}
context.game.inventory={status="ok",checksums_valid=true,capacities={["2"]=24},
    items={{inventory_type=5,item_id=5000001,slot=1},food}}
local item={}
context.game.player={status=function() return {slots={item=item}} end,use_item=function(id)
    item=id and {session_id=context.tick.script_id,input_action="use_item",input_item_id=id} or {}
    return true
end}
assert(manager.step(context,current) and item.input_item_id==2120000)
assert(current.active_request==hunt and published["agent.goal.request"].request_id==hunt.request_id)
item.feedback_session_id,item.dispatched=context.tick.script_id,true
food.quantity,pet.fullness=4,92
assert(manager.step(context,current) and not item.input_item_id and feed.status=="fed")
assert(current.active_request==hunt and published["agent.goal.cancel"]==cancel and starts==started)
assert(not current.maintenance.job and not current.maintenance.handoff)
pet.fullness,context.tick.time=62,context.tick.time+10
assert(manager.step(context,current) and item.input_item_id==2120000)
commands={{id="stop-meal",kind="stop",_ok=true}}
assert(manager.step(context,current) and not item.input_item_id and not current.active_request)
assert(feed.status=="unconfirmed" and not current.maintenance.feeding)

-- 危险地图上只提交一个宠物避险请求；停止和新命令会同时撤掉待发操作与移动。
context.agent_maintenance=true
context.tick.index=42
-- 已经出战且没有整套待穿装备时，只读快照就足够，不需要野图开窗或移动。
current.maintenance=worker.new(context)
assert(manager.step(context,current) and current.maintenance.pet.reason=="active")
assert(not current.maintenance.pet_window and not current.maintenance.handoff)
pet.active,context.game.character.pet_care.active_count=false,0
do
    -- 登录时已经在避险：新跟随只更新后续目标，不能中止原宠准备。一直跟随也要有机会召唤。
    local game, scene = context.game, context.scene
    local care = game.character.pet_care
    game.character.name,game.character.x,game.character.y,game.character.on_ground="Tester",0,0,true
    game.scene.players={{name="Leader",character_id=43,x=500,y=0}}
    game.scene.monsters_complete,game.scene.monsters=true,{}
    game.world.map_id,game.world.scene_generation=1,1
    scene.character_id,scene.map_id,scene.scene_generation=42,1,1
    scene.terrain.status="available"
    mobs[#mobs+1]={active=true} -- 野图有未定位的怪物，不能确认高台安全。
    local function follow(id,target)
        commands={{id=id,kind="follow",target=target,_ok=true}}
        assert(manager.step(context,current))
    end
    local function begin()
        current=manager.new()
        context.agent_login=true
        scene.terrain.monster_spawns={{template_id=100100}}
        assert(manager.step(context,current))
        local request=published["agent.goal.request"]
        assert(request.ground_only)
        follow("first","Other")
        assert(published["agent.goal.request"].epoch==request.epoch, "跟随不应撤掉原宠避险")
        return request
    end
    local function resume(action,status)
        context.agent_login=false
        context.agent_resume={character_id=42,resume=action.resume,operation=action.operation,
            result={ok=true,status=status,map_id=1,scene_generation=1}}
        current=manager.new()
        assert(manager.step(context,current))
        context.agent_resume=nil
    end
    begin()
    scene.terrain.monster_spawns={}
    follow("second","Leader")
    local check=current.maintenance.handoff
    assert(check.operation.kind=="pet_login" and not current.follow)
    resume(check,"stored")
    local summon=current.maintenance.handoff
    assert(summon.operation.kind=="pet_summon" and not current.follow)
    pet.active,care.active_count=true,1
    resume(summon,"active")
    assert(current.active_request.request_id=="second" and current.maintenance.report.pet=="active")
    assert(manager.step(context,current) and published["agent.goal.request"].target=="Leader")
    pet.active,care.active_count=false,0
    assert(manager.step(context,current) and not current.maintenance.job, "出战后收起不再次召唤")
    local function blocked()
        local request=begin()
        local scheduler=current.sessions["agent:scheduler"]
        facts[protocol.REFUGE_TOPIC]={session_id=scheduler.session_id,value={epoch=request.epoch,reason="no_refuge"}}
        follow("latest","Leader")
        facts[protocol.REFUGE_TOPIC]=nil
        assert(manager.step(context,current) and published["agent.goal.request"].target=="Leader")
        assert(current.maintenance.report.pet=="deferred" and not current.maintenance.handoff)
    end
    blocked()
    -- 领奖交接后移动尚未待位，安全即停下召唤。回执不明时仍继续跟随且不再双击。
    local handoff=require("lib.agent.handoff")
    local world=require("lib.world").observe(context)
    local wake=assert(handoff.publish(context,current,world,"reward",current.rewards,
        {reward="daily",history={day=1,character_id=42,online={}}}))
    context.reward_resume={session=wake.session,status="confirmed"}
    current=manager.new()
    assert(manager.step(context,current) and current.follow_report.phase=="tracking")
    context.reward_resume=nil
    assert(os.remove(context.state.bot_root.."/reward.request"))
    assert(os.remove(context.state.bot_root.."/reward-state.lua"))
    scene.terrain.monster_spawns={}
    assert(manager.step(context,current) and not current.follow)
    summon=current.maintenance.handoff
    assert(summon.operation.kind=="pet_summon" and summon.operation.item_id==pet.item_id)
    resume(summon,"unconfirmed")
    assert(current.maintenance.report.pet=="summon_unconfirmed" and current.active_request.request_id=="latest")
    assert(manager.step(context,current) and not current.maintenance.job)
    blocked()
    pet.instance="5"
    scene.terrain.monster_spawns={}
    assert(manager.step(context,current) and current.follow and not current.maintenance.job)
    assert(current.maintenance.report.pet=="pet_target_changed")
    pet.instance="4"
    blocked()
    local previous=current.active_request
    current.follow=nil
    current.maintenance.job={kind="supply",auto=true,previous=previous}
    current.active_request={kind="navigate",request_id="supply-leg",maintenance=true}
    current.maintenance.child=current.active_request
    follow("replacement","Leader")
    assert(current.active_request.login_pet.instance=="4" and current.maintenance.report.pet=="deferred")
    game.character.pet_care.inventory_complete=false
    scene.terrain.monster_spawns={}
    assert(manager.step(context,current) and current.follow and not current.maintenance.job)
    game.character.pet_care.inventory_complete=true
    assert(manager.step(context,current) and current.maintenance.handoff.operation.kind=="pet_summon")
    assert(current.maintenance.job.previous.request_id=="replacement")
    blocked()
    pet.active,care.active_count=true,1
    assert(manager.step(context,current) and current.follow and current.maintenance.report.pet=="active")
    assert(not current.maintenance.handoff)
    pet.active,care.active_count=false,0
    blocked()
    commands={{id="halt",kind="stop",_ok=true}}
    assert(manager.step(context,current))
    scene.terrain.monster_spawns={}
    assert(manager.step(context,current) and not current.active_request and not current.maintenance.job)
    assert(current.maintenance.report.pet=="cancelled")
    mobs[#mobs]=nil
    context.agent_login=false
    scene.terrain.monster_spawns={{template_id=100100}}
end
for _,command in ipairs({{id="stop-pet",kind="stop",_ok=true},
    {id="move-now",kind="move",move_kind="npc",target='A\n"B',_ok=true}}) do
    current.maintenance=worker.new(context)
    assert(manager.step(context,current))
    local request=published["agent.goal.request"]
    assert(request.ground_only and not current.maintenance.handoff and not current.active_request)
    assert(manager.step(context,current) and published["agent.goal.request"].epoch==request.epoch)
    commands={command}
    assert(manager.step(context,current))
    local next_request=published["agent.goal.request"]
    assert(not current.maintenance.pet_window and not current.maintenance.job and not current.maintenance.handoff)
    if command.kind=="stop" then
        assert(next_request.kind=="idle" and next_request.epoch==command.id)
    else
        assert(next_request.kind=="navigate" and next_request.request_id==command.id)
    end
end

-- 穿过实际邮箱边界：两个技能号都需为正 int32，群攻不能漏进普通战斗或赶路命令。
assert(os.execute("mkdir -p tmp/bot-test-build/hunt-cli/queue"))
local inbox = {state = {bot_root = "tmp/bot-test-build/hunt-cli"}}
local area_fields = "session_id=main\ncharacter_id=42\nmap_id=1\nregion_left=10\nregion_top=20\nregion_right=30\nregion_bottom=40\n"
for index, case in ipairs({
    {"hunt", "skill_id=2001005\narea_skill_id=2111002"},
    {"hunt", "area_skill_id=2111002"},
    {"hunt", "skill_id=1\narea_skill_id=0", "invalid_skill"},
    {"hunt", "area_skill_id=2147483648", "invalid_skill"},
    {"hunt", "area_skill_id=1.5", "invalid_skill"},
    {"move", "area_skill_id=2111002", "unknown_field"},
    {"combat", "area_skill_id=2111002", "unknown_field"},
    {"hunt", "map_id=0\nmob_ids=" .. maximum, nil, maximum},
    {"hunt", "map_id=1\nmob_ids=", "invalid_mob_ids"},
    {"hunt", "map_id=1\nmob_ids=001", "invalid_mob_ids"},
    {"hunt", "map_id=1\nmob_ids=1,,2", "invalid_mob_ids"},
    {"hunt", "map_id=1\nmob_ids=1,1", "invalid_mob_ids"},
    {"hunt", "map_id=1\nmob_ids=" .. maximum .. ",1", "invalid_mob_ids"},
    {"hunt", "mob_ids=1", "invalid_map_id"},
    {"hunt", "map_id=-1\nmob_ids=1", "invalid_map_id"},
    {"move", "map_id=1\nmob_ids=1", "unknown_field"},
    {"combat", area_fields .. "mode=area_continuous\nmob_ids=100100,100101", nil, "100100,100101"},
    {"combat", area_fields .. "mode=area_single\nmob_ids=" .. maximum, nil, maximum},
    {"combat", area_fields .. "mode=objects\nobject_ids=7\nmob_ids=1", "invalid_mob_ids"},
    {"combat", area_fields .. "proximity_range=90\nskill_id=2001005\nmob_ids=1", "invalid_mob_ids"},
    {"combat", area_fields .. "mob_ids=2147483648", "invalid_mob_ids"},
}) do
    local slot = assert(io.open(inbox.state.bot_root .. "/queue/slot1.cmd", "w"))
    slot:write("id=probe", index, "\nkind=", case[1], "\nsource=cli\nttl=0\n", case[2], "\n")
    slot:close()
    local command = assert(mailbox.poll(inbox, 1)[1])
    assert(command._ok == (case[3] == nil) and command._reason == case[3])
    if command._ok then
        if case[4] then assert(command.mob_ids == case[4]) else assert(command.area_skill_id == "2111002") end
    end
    assert(os.remove(command._path))
end
print("agent manager integration tests passed")
