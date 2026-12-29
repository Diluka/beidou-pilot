-- 跑正式 scheduler 和 movement 入口，只替换时钟、客户端事实、总线与按键。
local function session(path)
    local sandbox = setmetatable({}, {__index = _G})
    assert(loadfile(path, "t", sandbox))()
    return sandbox.main
end
local schedule, move = session("bot/agent_scheduler.lua"), session("bot/agent_movement.lua")
local function scenario(root)
    local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
    nav.platforms = {
        {index = 1, left = 0, right = 300, segments = {0, 300, 100, 100}, open_left = true, open_right = true},
        {index = 2, left = 100, right = 200, segments = {100, 200, 40, 40}, open_left = true, open_right = true},
    }
    nav.ropes, nav.walls = {}, {}
    nav.candidates = {walk = {}, step = {}, drop = {}, jumpup = {1, 2, 150, 150, 60}, rope = {}}
    local data = {status = "available", navigation = nav, monster_spawns = {}}
    local scene = {map_id = 1, scene_generation = 1, character_id = 7, terrain = data, ready = true}
    local c = {id = 7, x = 20, y = 100, on_ground = true, hp = 100}
    local mobs = {{x = 60, y = 100, active = true}}
    local game = {character = c, world = scene, scene = {monsters = mobs, monsters_complete = true}}
    local facts, queue = {["agent.goal.request"] = {kind = "idle", epoch = "boot"}}, {}
    local e = {scene = scene, data = data, mobs = mobs, c = c, game = game, facts = facts, accepts = 0}
    local shared = {
        read = function(topic)
            if facts[topic] ~= nil then return {value = facts[topic], session_id = e.scheduler_id} end
        end,
        publish = function(topic, value)
            assert(topic ~= "agent.task.combat" or e.hunting, "refuge must not start combat")
            facts[topic] = value
            return true
        end,
    }
    local events = {
        publish = function(topic, value)
            if topic == "idle.refuge" then
                e.reason = value.reason
                if value.reason == "repeated_hp_loss" then e.danger = value end
            end
            if topic == "movement.accept" then e.accepts = e.accepts + 1 end
            if topic == "movement.result" then e.result = value.status end
            queue[#queue+1] = {topic = topic, value = value}
            return true
        end,
        poll = function() local batch = queue; queue = {}; return {events = batch} end,
    }
    game.player = {
        status = function() return {slots={item={}}} end,
        move = function(dir) e.held = dir; return true end,
        jump = function(held) e.jump = held ~= false; return true end,
        stop = function(scope) assert(scope == "owned"); e.held, e.jump = nil, false; return true end,
    }
    local function context(id)
        return {state = {bot_root = root or "tmp/bot-test-build"}, tick = {script_id = id},
            game = game, scene = scene, shared = shared, events = events}
    end
    local s, m = context("scheduler"), context("movement")
    e.context = context
    function e.tick(time, skip_move)
        s.tick.time, m.tick.time = time, time
        assert(schedule(s))
        if not skip_move then assert(move(m), m.state.movement_error) end
        return facts["agent.task.movement"]
    end
    return e
end

local e = scenario()
do
    -- 实图 8 号绳中部的 in00：向平台 23 攀爬时会换图，不能把它当中转或停留点。
    local f = scenario()
    f.scene.map_id = 104040000
    f.data.navigation = dofile("bot/test/fixtures/map_104040000.lua")
    f.data.portals = {
        {index = 7, name = "in00", type = 3, x = 958, y = -851, target_map_id = 104040001},
        {index = 15, name = "st01", type = 1, x = 1058, y = -695, target_map_id = 999999999},
    }
    local graph = require("lib.movement.graph")
    local terrain = require("lib.terrain")
    local options = {start_x = 1062, current_attributes = true, allow_overhead_drop = true, allow_walkoff_drop = true}
    assert(terrain.plan(graph.build(f.data, f.scene.map_id), 19, 23, options), "普通导航不改动")
    local safe = graph.build(f.data, f.scene.map_id, true)
    assert(not terrain.plan(safe, 19, 23, options), "避险不能经跨图绳去上层")
    assert(terrain.plan(safe, 19, 20, options), "邻层无跨图风险仍可用")
    f.c.x, f.c.y, f.c.on_ground, f.c.on_rope = 958, -805, false, true
    f.mobs[1] = {x = 80, y = -565}
    f.tick(0)
    assert(not f.tick(5) and f.reason == "no_refuge" and not f.held, "已挂在跨图绳上不再攀爬")
    -- 执行体独立读取地形，即便收到指向这根绳的旧任务也不提交 Up。
    local worker = f.context("movement")
    worker.tick.time = 5.1
    f.facts["agent.task.movement"] = {task_id = "old", executor = "movement", goal_kind = "rope",
        request_kind = "idle", rope = 8, x = 958, y = -900, map_id = f.scene.map_id, scene_generation = 1}
    f.facts["agent.control.movement"] = {task_id = "old", action = "run"}
    assert(move(worker) and f.result == "blocked" and not f.held and not f.jump)
end
do
    -- 角色的行走终点容差可能吞掉短接缝；无刷点的远端也与刷点连续相通。
    local f = scenario()
    local nav = f.data.navigation
    nav.platforms = {
        {index = 1, left = 0, right = 100, segments = {0, 100, 100, 100}, open_left = true, open_right = true},
        {index = 2, left = 100, right = 110, segments = {100, 110, 100, 100}, open_left = true, open_right = true},
        {index = 3, left = 110, right = 200, segments = {110, 200, 100, 100}, open_left = true, open_right = true},
        {index = 4, left = 200, right = 300, segments = {200, 300, 100, 100}, open_left = true, open_right = true},
    }
    nav.candidates.jumpup, nav.candidates.walk = {}, {2, 3, 103, 124, 0, 3, 4, 192, 214, 0}
    f.data.monster_spawns, f.mobs[1], f.c.x = {{x = 20, y = 100}}, nil, 250
    f.tick(0)
    assert(not f.tick(5) and f.reason == "no_refuge", "刷点威胁沿短接缝和多段步行边传递")
end
do
    -- 104040000 的 18 和 19 层相差 67 像素。怪目前在另一端，但走到台下时体形可能覆盖落点。
    local f = scenario()
    f.scene.map_id = 104040000
    f.data.navigation = dofile("bot/test/fixtures/map_104040000.lua")
    f.c.x, f.c.y = 1064, -632
    f.mobs[1] = {x = 80, y = -565, attack_rect = {left = 60, right = 100, top = -635, bottom = -565}}
    f.tick(0)
    local task = f.tick(5)
    assert(task and task.platform == 20, "排除可能被邻层巡逻怪碰到的 19 层，不将碰到误作走到")
end
do
    -- 开发服 104040000：猪猪两次跳到 19 号平台相隔 23.5 秒，中间角色回过血、换过落点。
    local f = scenario()
    f.scene.map_id = 104040000
    f.data.navigation = dofile("bot/test/fixtures/map_104040000.lua")
    f.mobs[1] = {x = 80, y = -565}
    f.c.x, f.c.y, f.c.hp = 1062, -632, 104
    f.tick(0); f.tick(5)
    assert(f.reason == "safe_platform")
    f.c.on_ground, f.c.hp, f.c.x, f.c.y = false, 87, 1070, -640
    f.mobs[1].x, f.mobs[1].y = 1059, -637; f.tick(22)
    f.mobs[1].y = -565
    f.c.on_ground, f.c.x, f.c.y = true, 1064, -687; f.tick(23.1)
    f.c.x, f.c.y, f.c.hp = 1044, -632, 132; f.tick(27.5)
    assert(not f.danger and f.reason == "safe_platform")
    -- 在冲撞前一拍已决定改道，但角色仍在原地，不能提前丢掉归因。
    f.mobs[1].x, f.mobs[1].y = 1070, -636
    assert(f.tick(45.4, true).platform == 20)
    f.c.on_ground, f.c.hp, f.c.x, f.c.y = false, 115, 1036, -640
    f.mobs[1].x, f.mobs[1].y = 1066, -632; f.tick(45.5, true)
    assert(f.danger.anchor == 19 and f.danger.hp_before == 132 and f.danger.hp_after == 115)
    f.c.on_ground, f.c.y, f.mobs[1].y = true, -632, -565
    f.facts["agent.goal.request"].epoch = "retry"
    f.tick(46.6)
    assert(f.tick(51.7).platform == 20, "回到同一平台再次损血，避开该平台")
end
do
    local f = scenario()
    f.scene.map_id = 104040000
    f.data.navigation = dofile("bot/test/fixtures/map_104040000.lua")
    f.c.x, f.c.y, f.mobs[1] = 1044, -632, {x = 80, y = -565}
    f.tick(0); f.tick(5)
    f.c.hp = 90; f.tick(5.1)
    f.mobs[1].x, f.mobs[1].y = 1070, -636
    assert(f.tick(7, true).platform == 20)
    f.c.x = 1060; f.tick(7.1, true)
    f.c.on_ground, f.c.hp = false, 80; f.tick(7.2, true)
    assert(not f.danger, "改道后已在原平台迈步，不再将路上损血计到原避险点")
end
do
    -- 途中两次损血不能污染终点。到位后的首次损血即使很快补回也必须保留证据。
    local f = scenario()
    local nav = f.data.navigation
    nav.platforms[3] = {index = 3, left = 100, right = 200, segments = {100, 200, -20, -20},
        open_left = true, open_right = true}
    nav.candidates.jumpup = {1, 2, 150, 150, 60, 2, 3, 150, 150, 60}
    f.tick(0)
    assert(f.tick(5).platform == 2)
    f.c.hp = 90; f.tick(5.1)
    f.c.hp = 80; f.tick(5.2)
    f.c.x, f.c.y = 150, 40
    f.tick(5.3); f.tick(5.4); f.tick(5.5)
    assert(f.reason == "safe_platform" and not f.danger)
    f.c.hp = 70; f.tick(5.6)
    assert(f.reason == "hp_loss" and not f.danger)
    f.c.hp = 100; f.tick(5.7)
    f.game.scene.monsters_complete = false; f.tick(6.7)
    f.game.scene.monsters_complete, f.c.hp = true, 90
    local alternate = f.tick(7.2)
    assert(f.danger.kind == "platform" and f.danger.anchor == 2 and alternate.platform == 3)
    assert(f.accepts == 2, "到位后连续掉血立即改选其他平台")
end
do
    local f = scenario()
    f.c.x, f.c.y = 150, 40
    f.facts["agent.goal.request"] = {kind = "advance_refuge", epoch = "a", map_id = 1,
        scene_generation = 1, character_id = 7, ground_only = true}
    f.tick(0); f.tick(1.1)
    local function ready() return f.facts["agent.profession.refuge"].ready end
    assert(ready())
    f.c.hp = 90; f.tick(1.2)
    assert(not ready(), "掉血立即撤销交接")
    f.c.hp, f.c.on_ground = 70, false; f.tick(13.6)
    f.c.on_ground = true; f.tick(14.7)
    assert(f.danger.anchor == 2 and f.reason == "no_refuge" and not ready() and not f.held)
    f.facts["agent.goal.request"].epoch = "b"
    f.tick(30); f.tick(31.1)
    assert(not ready() and f.reason == "no_refuge", "同图重新申请不能重用实测危险点")
    f.scene.scene_generation, f.facts["agent.goal.request"].scene_generation = 2, 2
    f.tick(32); f.tick(33.1)
    assert(ready(), "新场景重新评估同编号平台")
end
do
    local f = scenario()
    f.c.x, f.c.y = 150, 40
    f.tick(0); f.tick(5)
    f.c.hp, f.c.on_ground = 90, false; f.tick(5.1)
    f.c.hp = 85; f.tick(5.2)
    assert(not f.danger, "已被击离平台，后续空中损血不属于旧点")
    f.c.y, f.c.on_ground, f.game.scene.monsters_complete = 100, true, false
    f.tick(6.2)
    f.c.hp = 80; f.tick(6.8)
    f.c.y, f.game.scene.monsters_complete = 40, true
    f.tick(8)
    assert(not f.danger and f.reason == "safe_platform", "离开后即使观察缺失，异地损血也不算到旧点")
end
do
    -- 原图刷点高于平台 97 像素；落脚点编号能确认来源，不能放宽实时怪物判断。
    local high = scenario()
    high.data.navigation.platforms[1].foothold_ids = {45}
    high.data.monster_spawns = {{x = 20, y = 3, foothold = 45}}
    high.tick(0)
    assert(high.tick(5).platform == 2)
    local unknown = scenario()
    unknown.data.monster_spawns = {{x = 20, y = 3, foothold = 45}}
    unknown.tick(0)
    assert(not unknown.tick(5) and unknown.reason == "monster_unlocated")
end
assert(not e.tick(0) and not e.tick(4.99))
local first = e.tick(5)
assert(first.platform == 2 and first.slots == "move" and e.reason == "moving_platform")
assert(e.tick(6).task_id == first.task_id and e.accepts == 1, "one route across scans")
e.c.x, e.c.y = 150, 40
e.tick(6.1); e.tick(6.2); e.tick(6.3)
assert(e.result == "arrived" and e.reason == "safe_platform" and not e.held and not e.jump)
e.tick(8)
assert(e.accepts == 1, "safe landing stays put")
e.c.on_ground, e.c.y = false, 100
e.tick(9)
assert(e.accepts == 1 and e.reason == "waiting_landing")
e.c.on_ground = true
assert(e.tick(10).task_id ~= first.task_id, "reselect after knockback")
e.facts["agent.goal.request"] = {kind = "idle", epoch = "stop"}
e.tick(10.1)
assert(e.result == "cancelled" and not e.held and not e.jump)
e.tick(15)
assert(e.accepts == 2)
e.tick(15.2)
assert(e.accepts == 3)
e.facts["agent.goal.request"] = {kind = "navigate", request_id = "manual", target_kind = "point", x = 10, y = 100}
assert(e.tick(15.3).x == 10 and e.facts["agent.goal.status"].request_id == "manual")
e.tick(23)
assert(e.accepts == 4, "an external request never competes with refuge")

e = scenario()
e.mobs[1].active = false
e.tick(0)
assert(not e.tick(5) and e.reason == "clear")
e.scene.scene_generation = 2
e.data.monster_spawns[1] = {x = 20, y = 100}
assert(not e.tick(6) and not e.tick(10))
assert(e.tick(11).platform == 2, "avoid static spawn even between waves")
e.mobs[1] = {x = 120, y = 40}
e.tick(12)
assert(e.result == "cancelled" and not e.held, "target now occupied")
e.tick(13)
assert(e.accepts == 1 and e.reason == "no_refuge")
e.mobs[1].x = nil
e.tick(14)
assert(e.reason == "monster_unlocated")
e.game.scene.monsters_complete = false
e.tick(15)
assert(e.reason == "observation_unavailable" and e.accepts == 1)

e = scenario()
e.tick(0)
e.tick(5, true)
e.facts["agent.goal.request"] = nil
e.tick(5.1)
assert(not e.held and not e.jump and e.result == "cancelled", "cancel before first movement tick")
e.tick(20)
assert(e.accepts == 1, "missing manager is not idle")

e = scenario()
e.tick(0)
e.facts["agent.profession.allocating"] = true
e.tick(2)
e.facts["agent.profession.allocating"] = false
assert(not e.tick(12) and not e.tick(14.9), "allocation pauses the idle clock")
assert(e.tick(15).platform == 2)
e.scene.scene_generation = 2
e.tick(15.1)
assert(e.result == "cancelled" and not e.held and not e.jump, "discard old scene route")
e.c.hp = 0
e.tick(25)
assert(e.accepts == 1)
e.c.hp = 100
e.tick(26)
e.tick(31, true)
e.tick(35, true) -- 没有执行体回应，调度器确认 executor_missing。
e.tick(35.1, true)
assert(e.reason == "no_refuge", "skip the failed target")
e.tick(46)
assert(e.accepts == 2, "retry after cooldown")

local root = "tmp/bot-test-build/idle"
assert(os.execute("mkdir -p " .. root))
local config = assert(io.open(root .. "/config.conf", "w"))
config:write("idle_refuge_delay=0\n")
config:close()
e = scenario(root)
assert(not e.tick(0) and not e.tick(100), "automatic refuge can be disabled")

-- 禁用避险时转职不能借道移动；重新授权覆盖旧的零延迟，不打断原狩猎请求。
do
    local manager = require("lib.agent.manager")
    local config_file = assert(io.open(root .. "/config.conf", "a"))
    config_file:write("target_job=232\nresident_rewards_enabled=0\n")
    config_file:close()
    local f = scenario(root)
    local ctx, state = f.context(string.rep("a", 32)), manager.new()
    local stopped, released = {}, false
    ctx.plugin_root, ctx.plugin_package_root = "bot", "bot"
    ctx.plugins = {
        start = function(id) return id end,
        stop = function(id, why) assert(why == "profession"); stopped[id] = true; return true end,
    }
    ctx.tick.session_status = function(id)
        return {status = stopped[id] and "cancelled" or "running", control_released = released}
    end
    local function control(t)
        ctx.tick.time, ctx.tick.index = t, (ctx.tick.index or 0) + 1
        return manager.step(ctx, state)
    end
    f.c.level, f.c.job = 29, 200
    f.hunting = true
    state.active_request = {kind = "hunt", request_id = "carry", character_id = 7,
        map_id = 1, scene_generation = 1, hp_floor = 0.3}
    state.hunt = {request_id = "carry", phase = "starting", version = 0}
    assert(control(0))
    f.scheduler_id = state.sessions["agent:scheduler"].session_id
    f.tick(0)
    assert(f.facts["agent.goal.status"].state == "active")
    f.c.level = 30
    assert(control(0.05) and ctx.state.profession_report.reason == "refuge_disabled")
    assert(f.facts["agent.goal.request"].request_id == "carry" and not next(stopped))
    config_file = assert(io.open(root .. "/config.conf", "a"))
    config_file:write("manage_refuge=1\n")
    config_file:close()
    local idle = scenario(root)
    assert(not idle.tick(0) and idle.tick(5).platform == 2)
    f.hunting = false
    assert(control(0.1) and not next(stopped))
    assert(f.tick(0.1).platform == 2 and f.facts["agent.control.combat"].action == "cancel")
    assert(f.facts["agent.goal.status"].state == "active")
    f.c.x, f.c.y = 150, 40
    f.tick(0.2); f.tick(0.3); f.tick(0.4)
    assert(f.reason == "safe_platform" and control(0.4) and not next(stopped))
    f.c.hp = 90
    f.tick(1.5)
    assert(control(1.5) and not next(stopped), "damage restarts the stability check")
    f.tick(2.6)
    assert(control(2.6) and not next(stopped), "普通触怪保护期内不能据一次静止就交接")
    f.tick(3.7); f.tick(4.8)
    local publisher = f.scheduler_id
    f.scheduler_id = "stale"
    assert(control(4.8) and not next(stopped), "another scheduler cannot approve an advance")
    f.scheduler_id = publisher
    f.mobs[2] = {x = 180, y = 40}
    assert(control(4.9) and not next(stopped), "转职放键前，即使站位和血量不变也要重查新进入的怪物")
    f.mobs[2] = nil
    f.tick(5); f.tick(6.1)
    assert(control(6.1) and next(stopped) and not io.open(root .. "/advance.request"))
    f.facts["agent.profession.refuge"] = nil -- 执行体退出时运行时收回其事实。
    released = true
    local action, reason = control(6.2)
    assert(action.job == 230 and reason == "advance_handoff")
    local path = root .. "/growth-advance.receipt.lua"
    local pending = assert(require("lib.profession.growth_receipt").load(path))
    assert(pending.active_request.request_id == "carry" and pending.hunt.request_id == "carry")
    assert(os.remove(root .. "/advance.request"))
    assert(os.remove(path))
end
-- 宠物准备复用同一条调度目标；待放键时即使角色没有移位，怪物到达也要重新避险。
do
    local manager = require("lib.agent.manager")
    local f = scenario(root)
    local ctx, state = f.context(string.rep("b", 32)), manager.new()
    local stopped, released = {}, false
    ctx.agent_maintenance, ctx.plugin_root, ctx.plugin_package_root = true, "bot", "bot"
    ctx.plugins = {
        start = function(id) return id end,
        stop = function(id, why) assert(why == "agent_handoff"); stopped[id] = true; return true end,
    }
    ctx.tick.session_status = function(id)
        return {status = stopped[id] and "cancelled" or "running", control_released = released}
    end
    local function control(t)
        ctx.tick.time, ctx.tick.index = t, (ctx.tick.index or 0) + 1
        local result = manager.step(ctx, state)
        f.scheduler_id = state.sessions["agent:scheduler"].session_id
        return result
    end
    f.c.level, f.c.job = 29, 200
    f.game.inventory = {status = "ok", checksums_valid = true, items = {{inventory_type = 5, slot = 1, item_id = 5000001}}}
    assert(control(0) and not state.maintenance.handoff)
    assert(f.facts["agent.goal.request"].ground_only and f.tick(0).platform == 2)
    f.c.x, f.c.y = 150, 40
    f.tick(0.2); f.tick(0.3); f.tick(0.4)
    assert(control(0.4) and not state.maintenance.handoff)
    f.tick(1.5)
    local publisher = f.scheduler_id
    f.scheduler_id = "stale"
    assert(control(1.5) and not state.maintenance.handoff)
    assert(f.scheduler_id == publisher and control(1.6) and state.maintenance.handoff.operation.kind == "pet_check")
    assert(control(1.7) and next(stopped))
    f.mobs[2], released = {x = 140, y = 40}, true
    assert(control(1.8) and not state.maintenance.handoff and not io.open(root .. "/agent-operation.request"))
    assert(control(2) and f.scheduler_id ~= publisher)
    f.tick(2)
    assert(f.reason == "no_refuge" and control(2.1) and not state.maintenance.handoff)
    f.mobs[2] = nil
    f.tick(3.2); f.tick(4.3)
    assert(control(4.3) and state.maintenance.handoff and f.accepts == 1)
    assert(control(4.4))
    local action = control(4.5)
    assert(action.kind == "agent_operation" and action.operation.kind == "pet_check")
    assert(os.remove(root .. "/agent-operation.request"))
end
do
    -- 仅有刷怪平台且无绳：不能把「没有输入」误作安全；换图后旧请求也不能授权。
    local f = scenario(root)
    f.data.monster_spawns = {{x = 150, y = 40}}
    f.facts["agent.goal.request"] = {kind = "advance_refuge", epoch = "a", map_id = 1,
        scene_generation = 1, character_id = 7}
    assert(not f.tick(0) and not f.tick(1.1))
    local reply = f.facts["agent.profession.refuge"]
    assert(not reply.ready and reply.reason == "no_refuge")
    f.scene.scene_generation = 2
    f.data.monster_spawns = {}
    f.facts["agent.profession.refuge"] = nil
    assert(not f.tick(2.2) and not f.facts["agent.profession.refuge"])
end
-- 挂绳没有可用的地面起点，先交还跟随；途中到达有刷点地图的安全高台仍要两次复核。
do
    local maintenance = require("lib.agent.maintenance")
    local f = scenario(root)
    local ctx = f.context(string.rep("c", 32))
    ctx.agent_maintenance, ctx.tick.time, ctx.tick.index = true, 0, 1
    f.scheduler_id = "pet-scheduler"
    local scheduler = {session_id = f.scheduler_id}
    local row = {inventory_type = 5, slot = 2, item_id = 5000001, instance = "4", active = false}
    f.c.pet_care = {character_id = 7, inventory_complete = true, active_count = 0, pets = {row}}
    f.game.inventory = {status = "ok", checksums_valid = true, items = {row}}
    f.c.on_ground, f.c.on_rope, f.mobs[1] = false, true, nil
    local worker = maintenance.new(ctx)
    local function step(t)
        ctx.tick.time, ctx.tick.index = t, ctx.tick.index + 1
        return maintenance.step(worker, ctx, nil, false, false, scheduler)
    end
    assert(not step(0))
    local follow = {kind = "follow", character_id = 7, target = "Leader"}
    worker.job.previous = follow
    f.facts["agent.goal.request"] = worker.pet_window.request
    f.tick(0)
    assert(step(0).status == "deferred" and follow.login_pet.instance == "4")
    local function resume()
        return maintenance.follow_pet(worker, ctx, follow, require("lib.world").observe(ctx))
    end
    assert(not resume() and not worker.handoff)
    f.c.on_ground, f.c.on_rope, f.c.x, f.c.y = true, false, 150, 40
    f.data.monster_spawns = {{x = 60, y = 100}}
    local start = assert(resume())
    worker.job, worker.pet_window, start.job.previous = start.job, start.window, follow
    assert(not step(1))
    f.facts["agent.goal.request"] = worker.pet_window.request
    f.tick(1)
    assert(not step(1) and not worker.handoff)
    f.tick(2.1)
    assert(step(2.1).kind == "yield" and worker.handoff.operation.kind == "pet_summon")
    row.instance = "5"
    assert(maintenance.release(worker, ctx, {}).status == "pet_target_changed" and not worker.handoff)
end
-- 商城回到同一张图会改变落点。整套已到账时只接续召唤、穿戴，不重选清单。
do
    local maintenance = require("lib.agent.maintenance")
    local f = scenario(root)
    local ctx = f.context(string.rep("c", 32))
    ctx.agent_maintenance, ctx.agent_login = true, true
    ctx.tick.time, ctx.tick.index = 0, 1
    f.c.x, f.c.y = 150, 40
    f.scheduler_id = "pet-scheduler"
    local scheduler = {session_id = f.scheduler_id}
    local care = {character_id = 7, generation = 1, pets = {}, active_count = 0, inventory_complete = true, equipment = {}}
    f.c.pet_care = care
    f.game.inventory = {status = "ok", checksums_valid = true, items = {}, equipped = {}}
    local worker = maintenance.new(ctx)
    local function step(t)
        ctx.tick.time, ctx.tick.index = t, ctx.tick.index + 1
        return maintenance.step(worker, ctx, nil, false, false, scheduler)
    end
    local function send(kind)
        local action = assert(maintenance.release(worker, ctx, {}))
        assert(action.operation.kind == kind and os.remove(root .. "/agent-operation.request"))
        return action
    end
    local function resume(action, result)
        result.map_id, result.scene_generation = f.scene.map_id, f.scene.scene_generation
        ctx.agent_resume = {character_id = 7, operation = action.operation, result = result, resume = action.resume}
        worker = maintenance.new(ctx)
        ctx.agent_resume = nil
    end
    -- 人在安全高台，底层只有活怪没有刷点，首购仍优先走本图指定的唯一普通门。
    f.data.return_map = 2
    f.data.portals = {{name="east",type=2,x=250,y=99,target_map_id=2}}
    f.game.scene.monsters_complete = false
    assert(not step(0) and not worker.child and not worker.handoff, "不完整的怪物观察不能授权回城")
    f.game.scene.monsters_complete = true
    local before = worker.pet_window.operation
    local first_move = assert(step(0))
    assert(first_move.kind=="move" and first_move.request.portal=="east" and not worker.handoff)
    assert(worker.pet_window.operation==before and before.kind=="pet_set_login")
    -- 目的地也有怪且有反向回城门，保留原清单并改为地面避险，不连续过门。
    first_move.request.request_id = "first-town"
    f.scene.map_id, f.scene.scene_generation = 2, 2
    f.data.return_map, f.data.portals[1].target_map_id = 1, 1
    assert(not maintenance.step(worker, ctx, {request_id="first-town",state="done"}))
    assert(not worker.child and not worker.handoff and worker.pet_window.operation==before)
    f.facts["agent.goal.request"] = worker.pet_window.request
    f.tick(0); f.tick(1.1)
    assert(step(1.1).kind == "yield")
    local purchase = send("pet_set_login")
    local manifest = purchase.operation.manifest:gsub(":0;", ":1;")
    local delivered = {ok = true, status = "delivered_set", character_id = 7, manifest = manifest,
        credit = 10, credit_after = 0, items = {}}
    for item, sn in manifest:gmatch("(%d+):(%d+):1;") do
        local i = #delivered.items + 1
        local slot = i == 1 and 1 or i - 1
        delivered.items[i] = {item_id = tonumber(item), sn = tonumber(sn), price = 1, slot = slot,
            instance = tostring(i), credit_after = 10 - i}
        f.game.inventory.items[i] = {item_id = tonumber(item), inventory_type = i == 1 and 5 or 1, slot = slot}
    end
    local id = delivered.items[1].item_id
    care.generation, f.scene.scene_generation = 2, 3
    care.pets[1] = {item_id = id, slot = 1, instance = "1", active = false, fullness = 90}
    f.c.x, f.c.y = 20, 100
    resume(purchase, delivered)
    assert(not step(2) and not worker.handoff and worker.pet_window.operation.kind == "pet_summon")
    f.facts["agent.goal.request"] = worker.pet_window.request
    assert(f.tick(2).platform == 2 and not step(2.1) and not worker.handoff)
    f.c.x, f.c.y = 150, 40
    f.tick(2.2); f.tick(2.3); f.tick(2.4); f.tick(3.5)
    assert(step(3.5).kind == "yield")
    -- 同一场景放键过程中再次被击退，旧落点也不能授权。
    f.c.x, f.c.y = 20, 100
    assert(not maintenance.release(worker, ctx, {}) and not worker.handoff)
    assert(not step(4) and worker.pet_window.operation.item_id == id)
    f.facts["agent.goal.request"] = worker.pet_window.request
    assert(f.tick(4).platform == 2)
    f.c.x, f.c.y = 150, 40
    f.tick(4.2); f.tick(4.3); f.tick(4.4); f.tick(5.5)
    assert(step(5.5).kind == "yield")
    local summon = send("pet_summon")
    care.active_count, care.pets[1].active = 1, true
    resume(summon, {ok = true, status = "active"})
    -- 单独召唤保留地面避险；出战后确有待穿清单才为此回城。
    assert(step(6).kind == "move" and worker.pet_window.operation.kind == "pet_wear_set")
    local pending = worker.pet_window.operation.item_id
    maintenance.cancel(worker)
    -- 即使没有活怪，只有静态刷怪点也优先回城。
    f.scene.map_id, f.scene.scene_generation, f.mobs[1] = 1, 4, nil
    f.data.return_map, f.data.portals[1].target_map_id = 2, 2
    f.data.monster_spawns = {{x=60,y=100}}
    resume({resume = {kind = "pet", auto = true}, operation = {kind = "pet_login", item_id = id, slot = 1}},
        {ok = true, status = "active"})
    local crossing = assert(step(6.1))
    assert(crossing.kind=="move" and crossing.request.portal=="east" and crossing.request.target_map_id==2)
    assert(worker.pet_window.operation.kind=="pet_wear_set" and worker.pet_window.operation.item_id==pending)
    maintenance.cancel(worker)
    worker = maintenance.new(ctx)
    local direct = assert(step(6.2))
    assert(direct.kind=="move" and direct.request.target_map_id==2 and not worker.handoff)
    assert(worker.pet_window.operation.kind=="pet_wear_set" and worker.pet_window.operation.item_id==pending)
    direct.request.request_id = "town"
    f.scene.map_id, f.scene.scene_generation = 2, 5
    f.data.monster_spawns, f.mobs[1] = {}, nil
    f.game.dialog = {dialog_open=true, npc_id=9000066,dialog_type=0,script_dialog_open=false,
        registered_talk_count=1,focused_talk_dialog_open=true,choices={},lines={"exploration"}}
    assert(maintenance.step(worker,ctx,{request_id="town",state="done"}).kind=="yield")
    local notice=send("dismiss_notice")
    f.game.dialog=nil
    resume(notice,{ok=true,status="dismissed"})
    assert(step(6.3).kind=="yield" and send("pet_wear_set").operation.item_id==pending)
    f.scene.map_id, f.scene.scene_generation, f.mobs[1] = 1, 6, {x=60,y=100,active=true}
    f.data.portals[1].script = "scripted"
    f.c.x, f.c.y = 150, 40
    -- 新会话只凭本次完整库存和出战回执续穿，登录快照并不能证明已经穿好。
    care.login_equipment = {["23"] = pending}
    resume({resume = {kind = "pet", auto = true}, operation = {kind = "pet_login", item_id = id, slot = 1}},
        {ok = true, status = "active"})
    assert(not step(7) and worker.pet_window.operation.kind == "pet_wear_set", "不走脚本门")
    f.facts["agent.goal.request"] = worker.pet_window.request
    f.tick(7); f.tick(8.1)
    assert(step(8.1).kind == "yield")
    local wear=send("pet_wear_set")
    assert(wear.operation.item_id == pending and wear.origin.hp==f.c.hp and wear.origin.x==f.c.x)
    -- 受击中断后核对前缀，按新的实际威胁重新择路，只交接余下八件。
    f.c.hp, f.c.x, f.c.y, f.data.portals[1].script = 85, 20, 100, nil
    care.equipment["23"] = table.remove(f.game.inventory.items,2).item_id
    resume(wear,{ok=true,status="interrupted",completed=1,character_id=7,pet_id=id,
        instance=wear.operation.instance,manifest=wear.operation.manifest})
    local retry=assert(step(8.2))
    assert(retry.kind=="move" and retry.request.portal=="east" and not worker.handoff)
    local next_op=worker.pet_window.operation
    assert(next_op.kind=="pet_wear_set" and next_op.item_id==delivered.items[3].item_id and next_op.slot==2)
    assert(next_op.manifest==wear.operation.manifest:gsub("^[^;]+;", ""))
end
assert(os.remove(root .. "/config.conf"))

-- 高台只能经本图门户到达，选点和执行必须使用相同的场景图。
e = scenario()
local nav = e.data.navigation
nav.platforms[2].segments = {100, 200, -60, -60}
nav.candidates.jumpup = {}
e.data.portals = {
    {index = 1, name = "low", type = 2, x = 20, y = 100, target_name = "high", target_map_id = 1},
    {index = 2, name = "high", type = 0, x = 150, y = -60},
}
e.tick(0)
assert(e.tick(5).platform == 2 and e.reason == "moving_platform")
e.tick(5.2)
assert(e.held == "up")

e = scenario()
nav = e.data.navigation
nav.platforms[2].segments = {100, 200, -60, -60}
nav.candidates.jumpup = {}
nav.ropes = {{index = 1, x = 150, y1 = -60, y2 = 100, platforms = {2, -60, 1, 100}}}
e.data.portals = {
    {index = 1, name = "left", type = 2, x = 20, y = 100, target_name = "right", target_map_id = 1},
    {index = 2, name = "right", type = 0, x = 260, y = 100},
}
e.data.monster_spawns = {{x = 110, y = -60}}
e.tick(0)
local rope = e.tick(5)
assert(rope.goal_kind == "rope" and rope.y == 20 and rope.rope == 1, "no safe platform; choose clear rope")
do
    local f = scenario()
    f.data.navigation, f.data.monster_spawns = nav, e.data.monster_spawns
    f.facts["agent.goal.request"] = {kind = "advance_refuge", epoch = "pet", map_id = 1,
        scene_generation = 1, character_id = 7, ground_only = true}
    assert(not f.tick(0) and f.reason == "no_refuge", "宠物操作不能借用绳上落点")
end
e.c.x, e.c.y, e.c.on_ground, e.c.on_rope = 150, 20, false, true
e.tick(5.1); e.tick(5.2); e.tick(5.3)
assert(e.result == "arrived" and e.reason == "safe_rope" and not e.held and not e.jump)
e.tick(8)
assert(e.accepts == 1)
e.c.on_rope = false
e.tick(9)
assert(e.reason == "waiting_landing", "proximity without attachment is not safe")
e.c.y, e.c.on_ground = 100, true
e.mobs[1] = {x = 150, y = 20}
e.tick(10)
assert(e.accepts == 1 and e.reason ~= "safe_rope", "occupied rope must not be selected")

-- 东部草丛：有地面怪短时无法投影。不能在攀绳途中撤单，也不能从安全平台跳下去找绳。
e = scenario()
nav = e.data.navigation
nav.platforms[2].segments = {100, 200, -60, -60}
nav.candidates.jumpup = {}
nav.ropes = {{index = 1, x = 150, y1 = -60, y2 = 100, platforms = {2, -60, 1, 100}}}
e.tick(0)
assert(e.tick(5).platform == 2)
e.c.x, e.c.y, e.c.on_ground, e.c.on_rope = 150, 40, false, true
e.mobs[1].y = -100
e.tick(6, true)
assert(e.facts["agent.control.movement"].action == "run", "don't interrupt the climb")
e.c.y, e.c.on_ground, e.c.on_rope = -60, true, false
e.mobs[1].y = 100
e.tick(6.1); e.tick(6.2); e.tick(6.3)
assert(e.reason == "safe_platform")
e.mobs[1].y = -100
e.tick(8)
assert(e.reason == "monster_unlocated" and e.accepts == 1)
e.mobs[1].y = 100
e.tick(9)
assert(e.reason == "safe_platform" and e.accepts == 1)
e.c.y, e.c.on_ground, e.c.on_rope = -20, false, true
e.facts["agent.goal.request"] = {kind = "idle", epoch = "stop-on-rope"}
e.tick(10)
assert(e.tick(15).rope == 1 and e.held == "down" and not e.jump, "resume on the same rope without jumping off")
e.c.y = 20
e.tick(15.1); e.tick(15.2); e.tick(15.3)
assert(e.reason == "safe_rope" and not e.held and not e.jump)
e.mobs[1].y = -100; e.tick(17)
assert(e.reason == "monster_unlocated", "挂绳时也不能用未知威胁确认安全")
e.mobs[1].y = 100; e.tick(18.1)
e.c.hp = 90; e.tick(18.2)
e.c.hp = 80; e.tick(19.8)
assert(e.danger.kind == "rope" and e.danger.anchor == 1 and e.reason == "no_refuge" and not e.held)
print("idle refuge integration tests passed")
