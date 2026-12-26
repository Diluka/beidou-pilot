package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- 只模拟共享事实、观察和按键，规划与每条边均由实际 movement 推进。
local executor = require("lib.movement.executor")
local protocol = require("lib.agent.protocol")
local directive = require("lib.agent.hunt_order").TOPIC
local task_topic = protocol.task_topic("movement")
local control_topic = protocol.control_topic("movement")
local feedback = protocol.state_topic("movement")
local combat_topic = protocol.state_topic("combat")

local function setup(x, y, fixture)
    fixture = fixture or dofile("bot/test/fixtures/synthetic.lua")
    local task = {
        executor = "movement", task_id = "walk", goal_id = "hunt", request_id = "request",
        hunt = true, directive_topic = directive, map_id = fixture.map_id, scene_generation = 1, hp_floor = 0.3,
    }
    local c = {x = x, y = y, hp = 100, max_hp = 100, on_ground = true, on_rope = false}
    local world = {ready = true, map_id = task.map_id, scene_generation = 1, character = c}
    local scene = {terrain = {status = "available", navigation = fixture.navigation}}
    local facts = {[task_topic] = task}
    local state, player = {}, {stops = 0, jumps = 0}
    local env = {now = 0, player = player, accepts = 0, results = {}}
    function env.observe() return world end
    function env.scene() return scene end
    function env.facing() return "right" end
    function env.read(topic) return facts[topic] and {value = facts[topic]} end
    function env.publish(topic, value, ttl)
        assert(protocol.flat(value))
        if value.walk_to then assert(ttl == protocol.ESCORT_TTL_MS) end
        facts[topic] = value
    end
    function env.event(topic, value)
        if topic == "movement.accept" then env.accepts = env.accepts + 1 end
        if topic == protocol.result_topic("movement") then env.results[#env.results + 1] = value end
    end
    function player.move(direction, axis)
        player.direction, player.axis = direction, axis
        return true
    end
    function player.jump(value)
        player.held = value ~= false
        if player.held then player.jumps = player.jumps + 1 end
        return true
    end
    function player.stop(scope)
        assert(scope == "owned")
        player.stops, player.direction, player.held = player.stops + 1, nil, false
    end
    local function step(version, phase, tx, ty, leave_rope)
        if version then
            facts[directive] = {
                version = version, phase = phase, goal_id = task.goal_id, request_id = task.request_id,
                mode = "area_continuous", leave_rope = leave_rope,
                map_id = task.map_id, scene_generation = 1, combat_id = "attack", movement_id = task.task_id,
                x = tx, y = ty, platform = 3, region_left = 0, region_right = 300, region_top = 0, region_bottom = 200,
            }
        end
        env.now = env.now + 0.1
        facts[feedback] = nil
        assert(executor.step(state, env))
        local report = facts[feedback]
        if report then
            assert(report.task_id == task.task_id and report.goal_id == task.goal_id and report.request_id == task.request_id)
            assert(type(report.hunt_version) == "number" and type(report.can_redirect) == "boolean")
        end
        return report
    end
    return step, c, player, env, facts, task
end

-- 目的地按脚点而不是怪物平台解析。转场/探路共用任务，行走中出手不撤方向。
do
    local step, c, p, env, facts, task = setup(40, 100)
    assert(step(1, "wait").can_redirect)
    local report = step(2, "travel", 90, 100)
    assert(report.walk_to == 90 and report.platform == 1 and report.can_redirect and p.direction == "right")
    local combat = {
        goal_id = "hunt", request_id = "request", task_id = "attack", map_id = task.map_id, scene_generation = 1,
        hunt_version = 2, phase = "engaged", reason = "attacking",
    }
    facts[combat_topic] = combat
    step()
    assert(p.direction == "right")
    assert(step(3, "scout", 5, 100).walk_to == 5 and p.direction == "left")
    c.x = 6
    assert(step().phase == "arrived" and not p.direction)
    assert(step().phase == "arrived" and #env.results == 0)
    combat.phase, combat.reason, combat.target_id = "need_facing", "left", 42
    assert(step(4, "fight").phase == "holding" and not p.direction)
    combat.hunt_version, combat.task_id = 4, "other"
    assert(step().phase == "holding" and not p.direction)
    combat.task_id = "attack"
    assert(step().phase == "turning" and p.direction == "left")
    combat.phase, combat.x, combat.y = "positioning", 80, 100
    report = step()
    assert(report.target_id == 42 and p.direction == "right" and report.walk_to == 80)
    combat.phase, combat.x, combat.y = "engaged", nil, nil
    c.action_idle = false
    for _ = 1, 24 do assert(step().phase == "executing" and p.direction == "right") end
    c.action_idle = true
    combat.hold_position = true
    assert(step().phase == "holding" and not p.direction and not p.held)
    combat.hold_position = nil
    combat.target_id = 43
    assert(step().phase == "holding" and not p.direction, "do not follow a previous target's stance")
    combat.phase, combat.x, combat.y = "positioning", 5000, 100
    report = step()
    assert(report.phase == "blocked" and report.target_id == 43 and not p.direction)
    assert(step().phase == "blocked" and #env.results == 0)
    assert(step(5, "travel", 80, 100).walk_to == 80)
    facts[directive] = nil
    assert(step().reason == "directive_missing" and not p.direction)
    assert(step(4, "fight").reason == "directive_stale" and not p.direction)
    assert(step(5, "travel", 80, 100).walk_to == 80)
    assert(step(6, "paused").phase == "paused" and not p.direction)
    assert(env.accepts == 1 and #env.results == 0)
    facts[control_topic] = {action = "cancel", task_id = task.task_id}
    assert(step().phase == "stopped" and env.results[1].status == "cancelled")
    step()
    assert(#env.results == 1 and env.accepts == 1)
end

-- 只有双确认后的慢拍重扫能自行复核转向；不沿用旧目标、站位、射线或朝向。
do
    local step, c, p, env, facts, task = setup(250, 120)
    c.job, c.mp, c.skills_complete, c.magic_origin_is_caster = 200, 100, true, true
    c.skills = {[2001004] = {level = 1, resource = {mpCon = 6, mad = 20}}}
    local mob = {object_id = 41, template_id = 100, x = 185, y = 120, active = true,
        attack_rect = {left = 175, right = 195, top = 90, bottom = 120}}
    local world = env.observe()
    world.monsters_complete, world.mobs = true, {mob}
    local clear = true
    env.aim = require("lib.hunt_range").aim
    local function trajectory(skill, target, direction)
        assert(skill == 2001004 and target == mob.object_id and direction == "left")
        return clear
    end
    env.attack_terrain = function() return trajectory end
    local function held(version)
        assert(step(version, "fight").phase == "holding" and not p.direction)
    end
    held(1)
    task.rescan, task.mob_ids = true, "100"
    assert(step(2, "fight").phase == "turning" and p.direction == "left")
    clear = false
    held(3)
    clear = nil
    held(4)
    clear, world.monsters_complete = true, false
    held(5)
    world.monsters_complete, task.mob_ids = true, "200"
    held(6)
    task.mob_ids, c.mp = nil, 0
    held(7)
    c.mp, mob.active = 100, false
    held(8)
    mob.active, c.on_ground = true, false
    held(9)
    c.on_ground = true
    facts[directive].skip_ids = "41"
    assert(step().phase == "holding" and not p.direction)
    task.skill_id = 2001005
    held(10)
    task.skill_id, env.character, c.buffs = nil, c, {{stat = "STUN"}}
    held(11)
    c.buffs = nil
    facts[directive].region_left = 200
    held()
    facts[directive].movement_id = "other"
    assert(step().reason == "directive_task_mismatch" and not p.direction)
    assert(step(12, "paused").phase == "paused" and not p.direction)

    -- 上一版仍可读也不能按它指示的方向走；贴身转向只认本轮主攻与实际动作框。
    facts[combat_topic] = {goal_id = task.goal_id, request_id = task.request_id, task_id = "attack",
        map_id = task.map_id, scene_generation = 1, hunt_version = 11, phase = "need_facing", reason = "right"}
    c.job, c.level, c.attack_profile = 300, 30, {weapon_id = 1452051, family = "bow", action_set = 3}
    c.skills = {[3000002] = {level = 8}, [3001005] = {level = 4, resource = {mpCon = 10, damage = 98, bulletCount = 2}}}
    world.inventory_info = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1452051}},
        items = {{item_id = 2060000, quantity = 2}}}
    mob.x, mob.attack_rect.left, mob.attack_rect.right = 230, 220, 240
    assert(step(13, "fight").phase == "turning" and p.direction == "left" and p.jumps == 0)
    world.inventory_info.items[1].quantity = 1
    held(14)
    world.inventory_info.items[1].quantity = 2
    c.id, c.party = 7, {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    facts[require("lib.hunt.band").TOPIC] = {request_id = task.request_id, goal_id = task.goal_id, map_id = task.map_id,
        scene_generation = 1, character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        phase = "active", scope_seq = 3, revision = 3, deadline = 10, x_min = 240, x_max = 260}
    assert(step().reason == "coord_scope_changed" and not p.direction)
    facts[directive].scope_seq = 3
    held() -- 贴身怪仍在分区外。
end

-- 慢拍重扫与战斗用同一份群攻覆盖；没有原地机会时只为当前同台主攻短移。
do
    local fixture = dofile("bot/test/fixtures/synthetic.lua")
    local nav = fixture.navigation
    nav.platforms[3].right, nav.platforms[3].segments[2], nav.terrain_right = 600, 600, 600
    nav.platforms[4], nav.ropes, nav.candidates.rope = nil, {}, {}
    local step, c, p, env, facts, task = setup(300, 120, fixture)
    c.job, c.mp, c.skills_complete = 100, 100, true
    c.attack_profile = {weapon_id = 1322005, family = "mace", action_set = 1}
    c.skills = {[1001005] = {level = 1, resource = {damage = 72, hpCon = 8, mpCon = 6, mobCount = 6}}}
    local world = env.observe()
    world.inventory_info = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1322005}}}
    local function mob(id, x)
        return {object_id = id, template_id = 100, x = x, y = 120, active = true,
            attack_rect = {left = x - 16, right = x + 16, top = 89, bottom = 120}}
    end
    env.aim, env.attack_terrain = require("lib.hunt_range").aim, function() return nil end
    env.facing = function() return "left" end
    task.rescan = true
    world.monsters_complete, world.mobs = true, {mob(1, 251), mob(2, 346), mob(3, 358)}
    step(1, "wait")
    local order = facts[directive]
    order.phase, order.region_right, order.version = "fight", 500, 2
    assert(step().phase == "turning" and p.direction == "right")
    c.skills[1001004] = {level = 1, resource = {damage = 108, mpCon = 6}}
    order.version = 3
    assert(step().phase == "turning" and p.direction == "right")
    task.skill_id, order.version = 1001004, 4
    assert(step().phase == "holding" and not p.direction)
    task.skill_id, task.area_skill_id, order.version = nil, 1001005, 5
    world.mobs = {mob(4, 490)}
    local report = step()
    assert(report.phase == "executing" and report.walk_to > c.x and report.walk_to < 490
        and report.target_id == 4 and p.direction == "right" and p.jumps == 0)
    c.x, order.version = 375, 6 -- 只进入部分动作框，必须继续找可靠站位。
    assert(step().walk_to > c.x and p.direction == "right")
    order.version, world.monsters_complete = 7, false
    assert(step().phase == "holding" and not p.direction)
    order.version, world.monsters_complete, world.mobs[1].can_fly = 8, true, true
    assert(step().phase == "holding" and not p.direction)
    order.version, world.mobs[1].can_fly, order.region_right = 9, false, 480
    assert(step().phase == "holding" and not p.direction)
    -- 补位允许选到右侧邻区的怪，不能为它走出当前分区。
    c.id, c.party, env.character = 7, {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}, c
    facts[require("lib.hunt.band").TOPIC] = {request_id = task.request_id, goal_id = task.goal_id, map_id = task.map_id,
        scene_generation = 1, character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        phase = "active", scope_seq = 3, revision = 3, deadline = 10, x_min = 350, x_max = 385, assist_px = 120}
    order.version, order.scope_seq, order.target_scope, order.region_right = 10, 3, "edge", 500
    assert(step().phase == "holding" and not p.direction)
end

-- 真实助跑、跳跃：改道不打断关键动作。空中没有可投影平台，落地后只执行最新版本。
do
    local step, c, p, env = setup(8, 100)
    local nav = env.scene().terrain.navigation
    nav.candidates.walk, nav.walls = {}, {}
    local report = step(1, "travel", 150, 80)
    assert(report.edge == "jumpup" and report.edge_phase == "settle" and not report.can_redirect)
    step()
    assert(step().edge_phase == "runup")
    local stops = p.stops
    report = step(2, "travel", 60, 100)
    assert(not report.can_redirect and p.direction == "right" and p.stops == stops)
    c.x = 90
    assert(step().edge_phase == "flight" and p.held)
    c.on_ground, c.x, c.y = false, 110, -20
    report = step(3, "scout", 175, 80)
    assert(not report.can_redirect and report.edge_phase == "flight" and not report.walk_to)
    assert(p.direction == "right" and p.stops == stops)
    c.on_ground, c.x, c.y = true, 150, 80
    report = step()
    assert(report.can_redirect and report.phase ~= "arrived" and not p.held)
    assert(step().walk_to == 175 and p.direction == "right" and p.jumps == 1)
    assert(env.accepts == 1 and #env.results == 0)
end

-- 下落中不因缺少平台投影跳过边控制，但长期等不到接地必须让指挥知晓。
do
    local step, c, p, env = setup(160, 80)
    env.scene().terrain.navigation.candidates.step = {}
    assert(step(1, "travel", 200, 120).edge == "drop")
    c.on_ground, c.x, c.y = false, 190, 90
    assert(step().edge_phase == "wait")
    env.now = env.now + 11
    local report = step()
    assert(report.phase == "blocked" and report.reason == "airborne_timeout" and not p.direction)
    assert(#env.results == 0)
end

-- 真实抓绳、攀爬、离绳链中间不能切到战斗站位。
do
    local step, c, p, env = setup(260, 120)
    local report = step(1, "travel", 280, 160)
    assert(report.edge == "rope_grab")
    for _ = 1, 15 do
        report = step()
        if report.edge_phase == "grab_flight" then break end
    end
    assert(p.held and not report.can_redirect)
    c.on_ground, c.on_rope = false, true
    assert(not step(2, "fight").can_redirect)
    report = step()
    assert(report.edge == "rope_climb" and p.direction == "down" and not report.can_redirect)
    c.y = 160
    assert(not step().can_redirect)
    assert(step().edge_phase == "dismount" and p.direction == "up")
    c.on_ground, c.on_rope, c.x = true, false, 268
    assert(step().can_redirect)
    assert(step().phase == "holding" and not p.direction and env.accepts == 1 and #env.results == 0)
end

-- 同区慢拍后在绳上重选：新指令只让离绳。只执行到第一出口，不能再走向原目标。
for _, mode in ipairs({"entry", "changed", "travel", "expired"}) do
    local step, c, p, env, facts, task = setup(260, 120)
    -- 在 4 号出口后再跨到 5 号平台，确认离绳时原路线尾段确已截断。
    local nav = env.scene().terrain.navigation
    nav.terrain_right = 400
    nav.platforms[5] = {index = 5, left = 300, right = 400, open_left = false, open_right = true,
        segments = {300, 400, 200, 200}}
    nav.candidates.step = {4, 5, 300, 320, -40}
    c.id, c.party = 7, {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    env.character = c
    local topic = require("lib.hunt.band").TOPIC
    local a = {request_id = task.request_id, goal_id = task.goal_id, map_id = task.map_id, scene_generation = 1,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8", phase = "active",
        scope_seq = 3, revision = 3, deadline = 10, x_min = 305, x_max = 401}
    step(1, "wait")
    facts[topic] = a
    local order = facts[directive]
    order.scope_seq, order.version = 3, 2
    order.phase, order.x, order.y = "travel", 340, 200
    for _ = 1, 15 do
        if step().edge_phase == "grab_flight" then break end
    end
    assert(p.held)
    c.on_ground, c.on_rope = false, true
    step()
    assert(step().edge == "rope_climb" and p.direction == "down")
    c.y = 130
    facts[topic] = {revision = 4}
    for k, v in pairs(a) do if k ~= "revision" then facts[topic][k] = v end end
    if mode == "changed" then facts[topic].scope_seq, order.scope_seq = 4, 4 end
    if mode == "expired" then facts[topic].deadline = env.now end
    order.version = 3
    if mode ~= "travel" then
        order.phase, order.reason, order.x, order.y = "scout", "coord_entry", c.x, c.y
        order.coord_entry, order.leave_rope = true, true
    end
    local report = step()
    if mode == "entry" then
        assert(report.applied_version == 3 and report.coord_revision == 4, "仍在旧指令上收尾，未落实同绳离绳")
        assert(report.edge == "rope_climb" and not report.can_redirect and p.direction == "down")
        facts[topic].revision = 5
        assert(step().coord_revision == 5)
        c.y = 160
        step()
        assert(step().edge_phase == "dismount")
        c.on_ground, c.on_rope, c.x = true, false, 268
        assert(step().phase == "arrived" and not p.direction)
        assert(step().phase == "arrived" and not p.direction and env.accepts == 1 and #env.results == 0)
    else
        assert(report.reason == "finishing_edge" and report.applied_version == 2 and report.coord_revision == 3)
    end
end

-- 认领可以在确实附着的攀爬段放键。跳抓没有挂稳前不能提前确认，解除也不重放旧路线。
for _, mode in ipairs({"release", "activate", "cancel", "no_exit"}) do
    local step, c, p, env, facts, task = setup(260, 120)
    local ropes = env.scene().terrain.navigation.ropes
    if mode == "no_exit" then ropes[1].y2 = 500 end
    if mode == "activate" then
        -- 绳的资源编号并非数组下标，不能从同一位置误取另一根绳。
        ropes[2] = {index = 2, x = 30, y1 = 400, y2 = 700, platforms = {}}
        ropes[1], ropes[2] = ropes[2], ropes[1]
    end
    c.id, c.party = 7, {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    env.character = c
    local report = step(1, "travel", 280, 160)
    for _ = 1, 15 do
        report = step()
        if report.edge_phase == "grab_flight" then break end
    end
    assert(p.held)
    local a = {request_id = task.request_id, goal_id = task.goal_id, map_id = task.map_id, scene_generation = 1,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8", phase = "hold",
        scope_seq = 3, revision = 3, deadline = 10}
    facts[require("lib.hunt.band").TOPIC] = a
    local order = facts[directive]
    order.version, order.phase, order.reason, order.scope_seq = 2, "paused", "coord_hold", 3
    c.on_ground = false
    assert(step().reason == "finishing_edge" and p.held)
    c.on_rope = true
    assert(step().reason == "finishing_edge")
    c.y = 130
    report = step()
    if mode == "no_exit" then
        assert(report.reason == "finishing_edge" and p.direction == "down" and not report.applied_version)
        goto continue
    end
    assert(report.phase == "paused" and report.reason == "coord_hold" and report.on_rope, "挂稳后仍在沿旧绳路移动")
    assert(report.scope_seq == 3 and report.applied_version == 2 and not p.direction and not p.held)
    assert(step().phase == "paused" and not p.direction and not p.held)
    if mode == "cancel" then
        facts[control_topic] = {action = "cancel", task_id = task.task_id}
        assert(step().phase == "stopped" and not p.direction and not p.held)
    else
        a.phase, a.scope_seq, a.revision = mode == "activate" and "active" or "release", 4, 4
        a.x_min, a.x_max = 0, 301
        order.scope_seq, order.version = mode == "activate" and 4 or nil, 3
        order.phase, order.reason, order.leave_rope, order.x, order.y = "scout", "scouting", true, c.x, c.y
        report = step()
        assert(report.hunt_version == 3 and report.edge == "rope_leave" and report.phase == "executing")
        for _ = 1, 5 do
            report = step()
            if report.edge_phase == "flight" then break end
        end
        assert(report.edge_phase == "flight" and p.held)
        c.on_rope, c.on_ground, c.x, c.y = false, true, 270, 160
        assert(step().phase == "arrived" and not p.held and not p.direction)
        assert(env.accepts == 1 and #env.results == 0)
    end
    ::continue::
end

-- 训练场Ⅰ：中间绳的离绳段暂不可用时，直接走侧面绳路，不重复规划整段 rope。
do
    local fixture = {map_id = 104040000, navigation = dofile("bot/test/fixtures/map_104040000.lua")}
    local terrain = require("lib.terrain")
    local graph = assert(require("lib.movement.graph").build(fixture, fixture.map_id))
    local options = {speed = 125, max_jump_height = 77.00625, allow_overhead_drop = true, allow_walkoff_drop = true}
    local arrivals = terrain.arrivals(graph, options)
    for i, source in ipairs(graph.platforms) do
        local reachable = arrivals(i, (source.left + source.right) / 2)
        for j in ipairs(graph.platforms) do
            assert(i == j or reachable[j], ("training field: %d -> %d"):format(i, j))
        end
    end
    local jump = assert(terrain.plan(graph, 21, 22, options))[1]
    assert(jump.kind == "horizontal_jump" and jump.directional_launch.launch_x > graph.platforms[22].right)
    for _, y in ipairs({-85, -325, -565}) do
        local step, _, player, env, _, task = setup(663, 215, fixture)
        task.block = "42:41"
        env.movement = function() return {max_speed = 125, max_jump_height = 77.00625} end
        local report = step(1, "travel", 675, y)
        assert(report.phase == "executing" and report.edge == "jumpup" and report.replans == 0 and player.direction)
    end

    -- 两侧的踏脚台也被封住时，应立即报告无路，不在同一指令下反复尝试。
    local step, _, p, _, _, task = setup(663, 215, fixture)
    task.block = "41:6,1:2,1:5"
    local report = step(1, "travel", 675, -85)
    assert(report.phase == "blocked" and report.reason == "no_path" and report.replans == 0 and not p.direction)
    assert(step().phase == "blocked")
end

-- 绳上启动先等指挥，特殊探路只按实际离绳落脚判定，不要求走回绳中间。
do
    local step, c, p, env = setup(260, 140)
    c.on_ground, c.on_rope = false, true
    local report = step(1, "wait")
    assert(report.on_rope and not report.can_redirect and not p.direction)
    report = step(2, "scout", c.x, c.y, true)
    assert(report.edge == "rope_leave" and not report.can_redirect)
    for _ = 1, 4 do
        if p.held then break end
        step()
    end
    assert(p.held)
    c.on_rope, c.x = false, 270
    assert(not step().can_redirect)
    c.on_ground, c.x, c.y = true, 295, 160
    assert(step().phase == "arrived" and not p.direction and not p.held and #env.results == 0)
end

-- 真实地图的同图门：按上后至落点确认前，即使仍在地面也不换向。
do
    local fixture = dofile("bot/test/fixtures/map_100000000.lua")
    local step, c, p, env, _, task = setup(5801, 454, fixture)
    task.block = "27:29,29:28,28:26"
    env.scene().terrain.portals = {
        {index = 26, name = "hp01", x = -377, y = 273, type = 10, target_map_id = 100000000, target_name = "hp01_1"},
        {index = 27, name = "hp01_1", x = 5801, y = 454, type = 10, target_map_id = 100000000, target_name = "hp01"},
    }
    local report = step(1, "travel", -377, 273)
    assert(report.edge == "portal" and not report.can_redirect)
    step()
    report = step()
    assert(report.edge_phase == "press" and p.direction == "up" and p.axis == "protected")
    report = step(2, "fight")
    assert(report.edge_phase == "wait" and not report.can_redirect)
    c.x, c.y = -377, 273
    assert(step().can_redirect and step().phase == "holding" and #env.results == 0)
end

-- 取消优先于飞行，撤回本会话的跳跃和方向输入，不等着陆。
do
    local step, c, p, env, facts, task = setup(8, 100)
    local nav = env.scene().terrain.navigation
    nav.candidates.walk, nav.walls = {}, {}
    step(1, "travel", 150, 80)
    step()
    step()
    c.x = 90
    assert(step().edge_phase == "flight" and p.held)
    c.on_ground = false
    facts[control_topic] = {task_id = task.task_id, action = "cancel"}
    assert(step().phase == "stopped" and not p.held and not p.direction)
    assert(env.results[1].reason == "goal_cancelled")
end

-- 同拍收任务与取消不派移动；换任务后可重新从低版号开始。调度丢失先放键，再终止。
do
    local step, _, p, env, facts, task = setup(10, 100)
    facts[control_topic] = {task_id = task.task_id, action = "cancel"}
    assert(step(7, "travel", 90, 100).phase == "stopped" and not p.direction)
    assert(env.results[1].reason == "goal_cancelled")
    task.task_id = "walk2"
    assert(step(7, "travel", 90, 100).hunt_version == 7 and p.direction == "right")
    task.task_id = "walk3"
    assert(step(1, "scout", 50, 100).hunt_version == 1 and p.direction == "right")
    facts[task_topic] = nil
    assert(step().phase == "waiting_task" and not p.direction)
    env.now = env.now + 3
    assert(step().phase == "stopped" and env.results[3].reason == "task_lost")
end

-- 站住不动必须有限次受阻；下一版可恢复，无沿途防御时不开放攻击窗口。
do
    local step, c, p, env, _, task = setup(10, 100)
    task.avoid_damage = false
    local report = step(1, "scout", 90, 100)
    assert(p.direction == "right" and report.can_redirect and not report.walk_to)
    for _ = 1, 100 do report = step() end
    assert(report.phase == "blocked" and report.reason == "no_progress" and not p.direction)
    assert(#env.results == 0 and step(2, "travel", 60, 100).phase == "executing")
    c.hp = 30
    assert(step().phase == "stopped" and env.results[1].reason == "hp_floor" and not p.direction)
end

print("hunt movement tests passed")
