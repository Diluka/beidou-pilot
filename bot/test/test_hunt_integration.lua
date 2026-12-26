-- 仅模拟客户端观察、共享事实、输入和时钟。使用正式调度、选点、导航与战斗执行体。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local scheduler = require("lib.agent.scheduler")
local handler = require("lib.agent.hunt_handler")
local orders = require("lib.agent.hunt_order")
local movement = require("lib.movement.executor")
local combat = require("lib.combat.executor")
local skills = require("lib.combat.skills")
local range = require("lib.hunt_range")
local protocol = require("lib.agent.protocol")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.terrain_left, nav.terrain_right = -2200, 2200
nav.platforms = {{index = 1, left = -2200, right = 2200, open_left = true, open_right = true,
    segments = {-2200, 2200, 100, 100}}}
nav.ropes, nav.walls = {}, {}
for key in pairs(nav.candidates) do nav.candidates[key] = {} end

local function pack(mobs, id, x, count, y)
    y = y or 100
    for i = 1, count do
        local px = x + i * 12
        mobs[#mobs + 1] = {object_id = id+i, x = px, y = y, active = true,
            attack_rect = {left = px-16, right = px+16, top = y-31, bottom = y}}
    end
end
local function scenario(navigation, spawns, mob_ids)
    navigation = navigation or nav
    local c = {id = 7, x = 0, y = 100, hp = 100, max_hp = 100, on_ground = true, action_idle = true,
        magic_origin_is_caster = true, job = 200, mp = 150, skills_complete = true,
        skills = {["2001005"] = {level = 20, resource = {mpCon = 20, mad = 40, attackCount = 2}}}}
    local world = {map_id = 1, scene_generation = 8, ready = true, character = c, mobs = {}, monsters_complete = true}
    local scene = {terrain = {status = "available", navigation = navigation, monster_spawns = spawns or {}}}
    local spec = {kind = "hunt", map_id = 1, character_id = 7, scene_generation = 8,
        hp_floor = 0.3, request_id = "hunt1", avoid_damage = true, mob_ids = mob_ids}
    local s, id
    local m, b, events, facts = {}, {}, {}, {}
    local env = {c = c, character = c, world = world, now = 0, face = "right", accepts = 0, moves = 0, casts = 0, stops = 0}
    local workers = {movement = {status = "running"}, combat = {status = "running"}}
    env.workers = {movement = "movement", combat = "combat"}
    env.session_status = function(key) return workers[key] end
    function env.restart(session)
        s = scheduler.new({handlers = {hunt = handler}, session_id = session})
        id = assert(scheduler.submit_goal(s, spec, env.now))
    end
    env.restart("first")
    env.observe = function() return world end
    env.scene = function() return scene end
    env.movement = function() return {max_speed = 125, max_jump_height = 77} end
    env.navigation = function() return navigation end
    env.facing = function() return env.face end
    env.aim, env.resolve = range.aim, skills.choose
    env.attack_terrain = function() return nil end
    env.read = function(topic)
        local fact = facts[topic]
        if fact and fact.expires > (env.real_now or env.now) then
            local result = {}
            for k,v in pairs(fact.value) do result[k] = v end
            return {value = result, session_id = fact.session_id}
        end
    end
    env.publish = function(topic, value, ttl)
        assert(protocol.flat(value) and #require("lib.io").encode(value) <= 1024)
        facts[topic] = {value = value, session_id = env.script_id, expires = (env.real_now or env.now)+ttl/1000}
        return true
    end
    env.event = function(topic, value, options)
        if topic == "hunt.decision" then assert(type(options) == "table") end
        if topic == "agent.handler_error" then error(value.reason) end
        if topic == "combat.accept" then env.accepts = env.accepts + 1 end
        if topic == "combat.attack" then env.attack = value end
        if topic == "movement.accept" then env.moves = env.moves + 1 end
        events[#events+1] = {topic = topic, value = value, source = env.script_id}
    end
    env.poll = function() local batch = events; events = {}; return {events = batch} end
    local move_api = {move = function(d) env.direction = d; return true end,
        jump = function(held) if held ~= false then env.jumps = (env.jumps or 0) + 1 end; return true end,
        stop = function(scope)
            assert(scope == "owned")
            env.stops = env.stops + 1
            env.direction = nil
        end}
    local skill_api = {skill = function(sid)
        if sid then assert(c.skills[sid] or c.skills[tostring(sid)]); env.casts = env.casts + 1 end
        env.skill = sid; return true
    end}
    function env.move_only()
        env.player, env.script_id, env.receipt = move_api, "movement", nil
        assert(movement.step(m, env))
        workers.movement.accepted_return_reason = env.receipt
    end
    function env.fight_only()
        env.player, env.script_id, env.receipt = skill_api, "combat", nil
        assert(combat.step(b, env))
        workers.combat.accepted_return_reason = env.receipt
    end
    function env.step(n, interval, offline)
        for _ = 1, n or 1 do
            env.now = env.now + (interval or 0.05)
            if env.real_now then env.real_now = env.real_now + (interval or 0.05) end
            env.player, env.script_id = nil, "scheduler" -- 指挥层不持有 player。
            assert(scheduler.step(s, env))
            if offline ~= "movement" and offline ~= "both" then env.move_only() end
            if offline ~= "combat" and offline ~= "both" then env.fight_only() end
        end
        return facts[orders.TOPIC].value
    end
    function env.cancel(interval) scheduler.cancel_goal(s, id, env.now); env.step(2, interval) end
    function env.status() return scheduler.goal_status(s, id) end
    function env.overrun()
        -- 在派发新决定前模拟原生预算钩子。真实入口下一拍恰好被维护暂停，不能漏掉 overrun。
        local publish, dispatch = env.publish, s.dispatch
        env.publish = function(topic, ...)
            if topic == orders.TOPIC then error("main.lua:117: tick execution budget exceeded", 0) end
            return publish(topic, ...)
        end
        local ok, reason = pcall(env.step)
        env.publish = publish
        assert(not ok and reason == "main.lua:117: tick execution budget exceeded")
        assert(s.dispatch == dispatch and env.status().state == "active")
        local script = setmetatable({}, {__index = _G})
        assert(loadfile("bot/agent_scheduler.lua", "t", script))()
        assert(script.main({state = {agent = s, agent_goal_id = id}, tick = {time = env.now, overrun = true},
            shared = {read = function() return {value = true} end}, events = {}}))
        return s.goals[id].runtime.order
    end
    function env.mobs(near, right, left)
        world.mobs = {}
        pack(world.mobs, 0, 100, near); pack(world.mobs, 10, 1100, right); pack(world.mobs, 20, -1100, left)
    end
    return env
end

-- 同一次 Hunt 被跳过后，旧确认、旧目标和移动方向都不能直接延续；两执行体重新确认后才重选。
do
    local e = scenario()
    e.mobs(1, 0, 0)
    local old = e.step(6)
    assert(old.phase == "fight" and e.skill)
    e.world.monsters_complete = false
    local pending = e.overrun()
    assert(pending.reason == "monsters_incomplete" and pending.version > old.version)
    assert(e.read(orders.TOPIC).value.version == old.version, "未提交的暂停不能当作放键回执")
    e.fight_only()
    e.world.monsters_complete = true
    e.mobs(0, 0, 6)
    local stop = e.step(1, 0.3, "combat")
    assert(stop.version > pending.version and stop.request_id == old.request_id and stop.reason == "executor_recheck")
    assert(e.step(2, 0.05, "combat").phase == "paused")
    e.fight_only()
    assert(not e.skill and not e.direction)
    local next_order = e.step(25)
    assert(next_order.phase == "travel" and next_order.x < 0 and next_order.version > stop.version,
        require("lib.io").encode(next_order))
    assert(next_order.goal_id == old.goal_id and e.accepts == 1 and e.moves == 1)
    e.overrun()
    e.cancel()
    assert(e.status().state == "cancelled" and not e.skill and not e.direction)
end
for _, failure in ipairs({"not a tick execution budget exceeded", {reason = "invalid"}}) do
    local e = scenario()
    e.mobs(1, 0, 0)
    e.step(4)
    local observe, event = e.observe, e.event
    e.observe = function() error(failure, 0) end
    e.event = function(topic, ...) if topic ~= "agent.handler_error" then return event(topic, ...) end end
    e.step(1, 0.05, "both")
    e.observe = observe
    assert(e.status().reason == "handler_error")
end
for _, reason in ipairs({"hp_floor", "map_changed"}) do
    local e = scenario()
    e.mobs(1, 0, 0)
    e.step(4)
    e.overrun()
    if reason == "hp_floor" then e.c.hp = 30 else e.world.scene_generation = 9 end
    e.step(2)
    assert(e.status().reason == reason and not e.skill and not e.direction)
end

-- 相邻两拍跨过沿途攻击反馈的 150ms，不等于移动执行体失联。
do
    local slow = scenario()
    slow.mobs(0, 6, 2)
    assert(slow.step(24).phase == "travel")
    local read = slow.read
    local expired = 0
    slow.read = function(topic)
        local fact = read(topic)
        if not slow.player and topic == protocol.state_topic("movement") and not fact then expired = expired + 1 end
        return fact
    end
    for _ = 1, 30 do
        slow.c.x = slow.c.x + 6
        slow.step(1, 0.2)
        assert(slow.status().state == "active", slow.status().reason)
    end
    assert(expired > 0 and slow.moves == 1 and slow.accepts == 1 and slow.direction == "right")
    slow.cancel()
end

-- 超预算的执行体不会提交终态或回执，但 Lua 状态还在。下一拍必须能接续同一任务。
for _, role in ipairs({"movement", "combat"}) do
    local t = scenario()
    t.mobs(1, 0, 0)
    local first = t.step(4)
    local observe, publish, event = t.observe, t.publish, t.event
    t.observe = function()
        if t.script_id == role then error("main.lua:117: tick execution budget exceeded", 0) end
        return observe()
    end
    t.publish = function(...)
        if t.script_id ~= role then return publish(...) end
        return false
    end
    t.event = function(...) if t.script_id ~= role then return event(...) end end
    local ok, why = pcall(t.step)
    assert(not ok and why:find("tick execution budget exceeded", 1, true))
    if role == "combat" then assert(not t.skill) else assert(not t.direction) end
    t.observe, t.publish, t.event = observe, publish, event
    local casts = t.casts
    assert(t.step(42, 0.1).goal_id == first.goal_id and t.status().state == "active" and t.casts > casts)
    t.cancel()
    assert(not t.direction and not t.skill)
end

-- 全程站定接战或按指令停手，慢帧时旧的 500ms 反馈已失效。只保活，不赋予业务权限。
for _, paused in ipairs({false, true}) do
    local slow = scenario()
    slow.mobs(1, 0, 0)
    assert(slow.step(4).phase == "fight")
    if paused then slow.world.monsters_complete = false end
    local casts = slow.casts
    slow.step(10, 0.55)
    assert(slow.status().state == "active" and slow.moves == 1 and slow.accepts == 1, slow.status().reason)
    assert(not slow.direction and (not paused or not slow.skill and slow.casts == casts))
    slow.cancel()
end

-- 慢拍时移动先于战斗；上轮转向已过期，必须从现场重算，不能一直等下一版反馈。
for _, interval in ipairs({0.5, 0.6, 1.25, 2.9759868}) do
    local e = scenario()
    e.face = "left"
    e.mobs(1, 0, 0)
    local first = e.step()
    assert(not e.direction and not e.skill and e.read(protocol.state_topic("combat")).value.reason == "right")
    e.world.mobs = {}
    pack(e.world.mobs, 40, -124, 1)
    if interval >= 1 then
        assert(e.step(1, interval).reason == "executor_recheck" and not e.direction and not e.skill)
    end
    assert(e.step(1, interval).phase == "fight" and e.skill and not e.direction, "不能照上轮要求朝右转")
    e.mobs(1, 0, 0)
    local turn = e.step(1, interval)
    assert(turn.version > first.version and e.direction == "right" and not e.skill)
    e.face = e.direction
    assert(e.step(1, interval).goal_id == first.goal_id and e.skill and not e.direction)
    assert(e.moves == 1 and e.accepts == 1)
    e.cancel(interval)
    assert(not e.direction and not e.skill)
end

-- 当前装备的读数中断只暂停；重新观察后才继续，换成不支持的武器不能借用旧射程。
for _, gap in ipairs({"inventory", "profile", "changed"}) do
    local t = scenario()
    local c = t.c
    c.job, c.level = 300, 30
    c.skills = {[3000002] = {level = 8}, [3001005] = {level = 4, resource = {mpCon = 10, damage = 98, bulletCount = 2}}}
    local profile = {family = "bow", weapon_id = 1452051, action_set = 3, move_action = 8}
    c.attack_profile = profile
    local inv = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1452051}},
        items = {{item_id = 2060000, quantity = 400}}}
    t.world.inventory_info = inv
    t.mobs(0, 5, 0)
    assert(t.step(15, 0.1).phase == "travel" and t.direction == "right")
    if gap == "inventory" then inv.checksums_valid = false else c.attack_profile = nil end
    t.step(2)
    assert(not t.direction and not t.skill and t.status().state == "active")
    if gap == "changed" then
        inv.equipped[1].item_id = 1402000
        t.step(2)
        assert(t.status().state == "failed" and not t.direction and not t.skill)
    else
        inv.checksums_valid, c.attack_profile = true, profile
        assert(t.step(10).phase == "travel" and t.direction == "right" and t.status().state == "active")
    end
end

-- 战斗中意外挂绳，移动等站位而战斗等接地。双方均无承诺动作时，复用从绳上开猎的离绳流程。
do
    local t = scenario(dofile("bot/test/fixtures/synthetic.lua").navigation)
    t.c.x, t.c.y, t.face = 245, 120, "left"
    pack(t.world.mobs, 0, 185, 1, 120)
    assert(t.step(4).phase == "fight")
    t.c.x, t.c.y, t.c.on_ground, t.c.on_rope = 260, 140, false, true
    local order = t.step(3)
    assert(order.leave_rope and t.direction and not t.skill)
    t.c.x, t.c.y, t.c.on_ground, t.c.on_rope = 270, 120, true, false
    assert(t.step(12).phase == "fight" and t.status().state == "active" and t.skill)
end

-- 自由狩猎原版可能选到附近窗口之外的另一只。不能在已能站定射击时反而穿怪走位。
for _, x in ipairs({210, 350}) do
    for _, clear in ipairs({true, false}) do
        local t = scenario()
        t.c.job, t.c.level = 300, 30
        t.c.skills = {[3000002] = {level = 8}, [3001005] = {level = 4, resource = {mpCon = 10, damage = 98, bulletCount = 2}}}
        t.c.attack_profile = {family = "bow", weapon_id = 1452051, action_set = 3, move_action = 8}
        t.world.inventory_info = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1452051}},
            items = {{item_id = 2060000, quantity = 400}}}
        pack(t.world.mobs, 0, 100, 1)
        pack(t.world.mobs, 1, x - 12, 1)
        if clear then t.attack_terrain = function() return function() return true end end end
        t.step(3, 0.6)
        assert(not t.direction and (t.skill == 3001005) == clear)
    end
end

-- 慢拍时即使背后也有一只可打怪，仍按本拍群攻覆盖转向；同台超距重新求站位。
for _, interval in ipairs({0.5, 0.6, 1.25, 2.9759868}) do
    for _, mode in ipairs({"turn", "walk"}) do
        local t = scenario()
        t.c.job = 100
        t.c.attack_profile = {weapon_id = 1322005, family = "mace", action_set = 1}
        t.c.skills = {[1001005] = {level = 1, resource = {damage = 72, hpCon = 8, mpCon = 6, mobCount = 6}}}
        t.world.inventory_info = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1322005}}}
        if mode == "turn" then
            t.face = "left"
            pack(t.world.mobs, 0, 34, 2)
            pack(t.world.mobs, 2, -61, 1)
        else
            pack(t.world.mobs, 0, 178, 1)
        end
        local first = t.step()
        if interval >= 1 then
            assert(t.step(1, interval).reason == "executor_recheck" and not t.direction and not t.skill)
        end
        local order = t.step(1, interval)
        local move = t.read(protocol.state_topic("movement")).value
        assert(order.version > first.version and t.direction == "right" and not t.skill)
        if mode == "turn" then
            assert(move.phase == "turning")
        else
            assert(move.phase == "executing" and move.walk_to and move.walk_to > t.c.x and move.walk_to < 190)
            t.c.x = 75 -- 中途仅部分动作框可命中，不能停在原地。
            t.step(1, interval)
            move = t.read(protocol.state_topic("movement")).value
            assert(move.walk_to > t.c.x and t.direction == "right" and not t.skill)
            t.c.x = move.walk_to
        end
        t.face = t.direction
        assert(t.step(1, interval).goal_id == first.goal_id and t.skill == 1001005 and not t.direction)
        assert(t.moves == 1 and t.accepts == 1 and not t.jumps)
        t.cancel(interval)
        assert(not t.direction and not t.skill)
    end
end

-- 位置和战斗反馈已经过期，不能一直清空的附近。超过心跳周期时首拍必须停手，
-- 之后每次只用两端刚处理的同一轮回执，重新观察战场，不重发 Goal。
for _, interval in ipairs({0.6, 1, 1.5, 2.9759868}) do
    local e = scenario()
    e.mobs(1, 0, 0)
    local initial = e.step(8)
    assert(e.skill)
    e.mobs(0, 6, 0)
    local first = e.step(1, interval)
    if interval >= 1 then assert(first.reason == "executor_recheck" and not e.skill and not e.direction) end
    local travel = e.step(3, interval)
    assert(travel.phase == "travel" and e.direction == "right" and travel.goal_id == initial.goal_id)
    e.mobs(0, 0, 5)
    assert(e.step(2, interval).phase == "travel" and e.direction == "left")
    e.mobs(1, 0, 0)
    local casts = e.casts
    assert(e.step(3, interval).phase == "fight" and e.casts > casts and not e.direction)
    for i = 1, 5 do
        e.mobs(i % 2, 6, 0)
        assert(e.step(1, interval).reason == "nearby" and not e.direction, "有怪后须重新确认连续空区")
    end
    assert(e.moves == 1 and e.accepts == 1)
    e.cancel(interval)
    assert(e.status().state == "cancelled" and not e.skill and not e.direction)
end

-- 不能靠历史成功、错误来源或实际没提交的返回值拼出双确认。
for _, role in ipairs({"movement", "combat"}) do
    for _, key in ipairs({"task_id", "dispatch", "session_id", "scene_generation", "executor", "map_id", "state"}) do
        local e = scenario()
        e.mobs(1, 0, 0)
        e.step(8)
        assert(e.step(1, 1.5).reason == "executor_recheck")
        local worker = e.session_status(role)
        local receipt = worker.accepted_return_reason
        worker.return_reason = receipt
        worker.accepted_return_reason = {}
        for k,v in pairs(receipt) do worker.accepted_return_reason[k] = v end
        worker.accepted_return_reason[key] = "wrong"
        assert(e.step(1, 1.5, role).reason == "executor_recheck" and not e.direction and not e.skill, key)
        worker.accepted_return_reason = receipt
        assert(e.step(1, 1.5, role).reason == "executor_recheck" and not e.direction and not e.skill, key)
        e.step(4, 1.5, role)
        assert(e.status().reason == "executor_missing", key)
    end
end

-- 最后一拍之后只剩旧的 ACK 和状态；重读旧事实不能从读取时刻再多给一次超时。
for _, offline in ipairs({"movement", "combat"}) do
    local lost = scenario()
    lost.mobs(1, 0, 0)
    lost.step(8, 0.125)
    lost.step(24, 0.125, offline)
    assert(lost.status().state == "active", "仅超过三秒才判失联")
    lost.step(1, 0.125, offline)
    assert(lost.status().reason == "executor_missing", "不得将旧回执的 TTL 叠加给失联期限")
end

-- 原版复现：调度器先于执行体运行，间隔 2.9759868 秒加上上一拍的 ACK 旧龄已超过三秒。
-- 两个执行体并未退出。复帧只发布停手指令，双侧重新确认后才从新落点开战。
do
    local delayed = scenario()
    delayed.mobs(0, 6, 2)
    local old = delayed.step(8, 1/30)
    local paused = delayed.step(1, 2.9759868)
    assert(delayed.status().state == "active" and paused.reason == "executor_recheck")
    assert(paused.phase == "paused" and paused.version > old.version and not delayed.skill and not delayed.direction)
    local resumed = delayed.step(10, 1/30)
    assert(resumed.goal_id == old.goal_id and resumed.version > paused.version and delayed.status().state == "active")
    assert(delayed.moves == 1 and delayed.accepts == 1)
end

do
    local delayed = scenario()
    delayed.mobs(0, 6, 2)
    local old = delayed.step(24)
    assert(old.phase == "travel" and delayed.direction == "right")
    delayed.c.x = -1200
    for _, interval in ipairs({3, 3, 40, 106, 163}) do
        local paused = delayed.step(1, interval)
        assert(delayed.status().state == "active" and not delayed.skill and not delayed.direction)
        assert(paused.phase == "paused" and paused.reason == "executor_recheck" and not paused.x)
    end
    local resumed = delayed.step(3)
    assert(resumed.phase == "fight" and resumed.reason == "nearby" and resumed.region_right == -1000)
    assert(resumed.goal_id == old.goal_id and delayed.moves == 1 and delayed.accepts == 1)
    assert(delayed.skill and not delayed.direction)
end

-- 停顿前因观察不全而暂存的旧路线也必须作废，不能从暂停快照直达旧目标。
do
    local delayed = scenario()
    delayed.mobs(0, 6, 2)
    assert(delayed.step(24).phase == "travel" and delayed.direction == "right")
    delayed.world.monsters_complete = false
    assert(delayed.step().reason == "monsters_incomplete")
    delayed.world.monsters_complete = true
    delayed.mobs(1, 6, 2)
    assert(delayed.step(1, 40).reason == "executor_recheck")
    assert(delayed.step(2).reason == "nearby" and delayed.skill and not delayed.direction)
end

-- 窗口暂停会扣掉业务时钟，但原生共享确认仍会过期。恢复的第一拍不能续发旧路线或攻击。
for _, nearby in ipairs({0, 1}) do
    local delayed = scenario()
    delayed.mobs(nearby, 6, 2)
    local old = delayed.step(24, 0.05)
    local casts = delayed.casts
    local clock = {state = {}, tick = {time = delayed.now + 0.05}, shared = {read = delayed.read},
        game = {dialog = {dialog_open = true, npc_id = 9900001}}}
    assert(not protocol.active_time(clock))
    clock.tick.time, clock.game.dialog = 107, nil
    delayed.real_now = clock.tick.time - 0.05
    delayed.c.x = -1000
    local paused = delayed.step(1, 0.05)
    assert(math.abs(protocol.active_time(clock) - delayed.now) < 0.001)
    assert(paused.reason == "executor_recheck" and paused.version > old.version)
    assert(not delayed.skill and not delayed.direction and delayed.casts == casts)
    assert(delayed.step(2).phase == "fight" and delayed.status().state == "active")
end

-- 单侧早已失联 2 秒；跨过两段不可观察时间，不能把旧缺席记录重置为零。
for _, offline in ipairs({"movement", "combat"}) do
    local lost = scenario()
    lost.mobs(1, 0, 0)
    lost.step(8, 0.125)
    lost.step(16, 0.125, offline)
    local casts = lost.casts
    for _, gap in ipairs({40, 163}) do
        assert(lost.step(1, gap, offline).reason == "executor_recheck")
        lost.step(4, 0.125, offline)
        assert(lost.status().state == "active" and lost.casts == casts and not lost.direction)
    end
    lost.step(1, 0.125, offline)
    assert(lost.status().reason == "executor_missing")
end

-- 复核须观察同一轮仍新鲜的两份确认，不能用已经过期的第一份拼接后一份。
do
    local split = scenario()
    split.mobs(1, 0, 0)
    split.step(8, 0.125)
    split.step(1, 40, "combat")
    split.step(8, 0.125, "both")
    local pause = split.step(2, 0.125, "movement")
    assert(pause.reason == "executor_recheck" and not split.skill and not split.direction)
    assert(split.step(2, 0.125).phase == "fight" and split.skill)
end

-- 即使遇到整段停顿，安全条件与停止仍然在恢复前生效。
for _, reason in ipairs({"character_dead", "hp_floor", "map_changed", "character_changed", "cancelled"}) do
    local interrupted = scenario()
    interrupted.mobs(1, 0, 0)
    interrupted.step(8)
    if reason == "character_dead" then interrupted.c.hp = 0
    elseif reason == "hp_floor" then interrupted.c.hp = 30
    elseif reason == "map_changed" then interrupted.world.scene_generation = 9
    elseif reason == "character_changed" then interrupted.c.id = 8
    else interrupted.cancel(40) end
    interrupted.step(1, 40)
    interrupted.step(3)
    assert(interrupted.status().reason == reason or reason == "cancelled" and interrupted.status().state == reason)
    assert(not interrupted.skill and not interrupted.direction)
end

local e = scenario()
e.mobs(2, 6, 3)
local first = e.step(3)
assert(first.phase == "fight" and first.local_area and e.casts > 0)
e.mobs(0, 6, 3)
local a = e.step(23)
assert(a.phase == "travel" and a.count == 6 and e.direction == "right")
e.mobs(0, 2, 5)
e.step(10) -- 一次领先不足以改道。
e.mobs(0, 5, 3)
assert(e.step(11).version == a.version)
e.mobs(0, 2, 5)
e.c.x = 30
local alt = e.step(22)
assert(alt.reason == "better_field" and alt.x < 0 and e.direction == "left", "redirect before A is empty")
e.mobs(0, 9, 2)
assert(e.step(20).version == alt.version, "do not bounce during cooldown")
e.mobs(0, 6, 0)
local next_order = e.step(22)
assert(next_order.x > 0 and next_order.reason == "field_empty")
e.c.x = 865
local fight = e.step(3)
assert(fight.phase == "fight" and fight.region_left == next_order.region_left, "hand off before entering the cluster")
e.mobs(0, 1, 9)
assert(e.step(22).version == fight.version, "finish the local group even if another group grows")
e.mobs(0, 0, 9)
assert(e.step(23).phase == "travel" and e.direction == "left")
assert(e.accepts == 1 and e.moves == 1 and e.status().state == "active")
e.cancel()
assert(e.status().state == "cancelled" and not e.direction and not e.skill)

-- 原场仍在，眼前只有一只。短暂出现、节省的路程抵不过怪数差时都不应折返。
for _, distant in ipairs({6, 2}) do
    local t = scenario()
    t.c.movement, t.c.on_rope, t.c.buffs_status, t.c.buffs = t.movement(), false, "ok", {}
    t.mobs(0, distant, 0)
    local travel = t.step(24)
    assert(travel.phase == "travel" and travel.count == distant and t.direction == "right")
    pack(t.world.mobs, 30, -120, 1)
    assert(t.step(10).version == travel.version)
    t.mobs(0, distant, 0)
    assert(t.step(12).version == travel.version)
    pack(t.world.mobs, 30, -120, 1)
    local chosen = t.step(23)
    if distant == 6 then
        assert(chosen.version == travel.version and t.direction == "right")
    else
        assert(chosen.reason == "better_field" and chosen.phase == "fight" and chosen.count == 1,
            "a smaller group in reach can save the long walk to two distant targets")
        assert(t.direction == "left")
        t.face = "left"
        t.step(3)
        assert(t.casts > 0 and t.moves == 1 and t.accepts == 1)
    end
    t.cancel()
    assert(not t.direction and not t.skill)
end

-- 竞争者在空中领先但落地时消失：没有一次错误的反向移动。
e = scenario(); e.mobs(0, 6, 3); a = e.step(24)
e.c.on_ground = false; e.mobs(0, 1, 7)
assert(e.step(23).version == a.version and not e.skill)
e.mobs(0, 6, 0); e.c.on_ground = true
assert(e.step(3).version == a.version and e.direction == "right")
e.world.monsters_complete = false
assert(e.step().reason == "monsters_incomplete" and not e.direction and not e.skill)
e.world.monsters_complete, e.c.mp = true, 0
assert(e.step().reason == "mp_insufficient" and e.status().state == "active")
e.c.mp = 150; e.mobs(1, 0, 0)
assert(e.step(12).phase == "fight" and e.casts > 0 and e.accepts == 1)
e.c.hp = 30; e.step(2)
assert(e.status().reason == "hp_floor" and not e.direction and not e.skill)

-- 转场观察缺失不回头；同群移动只调整目标脚点。调度器单独重启时，新任务不与旧版混淆。
e = scenario(); e.mobs(0, 6, 3); a = e.step(24)
e.c.x = 250; e.world.monsters_complete = false
assert(e.step().phase == "paused")
e.mobs(1, 6, 3); e.world.monsters_complete = true
local restored = e.step()
assert(restored.phase == "travel" and e.direction == "right")
e.world.mobs = {}; pack(e.world.mobs, 10, 1010, 6)
assert(e.step(12).version == restored.version, "keep an approach that still covers the same group")
e.world.mobs = {}; pack(e.world.mobs, 10, 1220, 6)
local moved = e.step(12)
assert(moved.reason == "field_moved" and moved.x > a.x + 70 and moved.region_left == a.region_left)
e.restart("second")
local resumed = e.step(25)
assert(resumed.goal_id ~= a.goal_id and resumed.combat_id ~= a.combat_id and e.direction == "right")
assert(e.status().state == "active" and e.moves == 2 and e.accepts == 2)

-- 滞空时可以累计空区观察，落脚后复核即切，不能再走一段旧路。
e = scenario(); e.mobs(0, 6, 3); a = e.step(24)
e.c.on_ground = false; e.mobs(0, 0, 3)
assert(e.step(25).version == a.version)
e.c.on_ground = true
assert(e.step(2).reason == "field_empty" and e.direction == "left")

-- 两只飞怪的射线持续未知。解禁不重启战斗；即使旧怪反复被选中也能转向新刷的远群。
do
    local t = scenario()
    t.c.skills = {["2001004"] = {level = 1, resource = {mpCon = 6, mad = 20}}}
    t.mobs(2, 0, 0)
    for _, mob in ipairs(t.world.mobs) do mob.can_fly, mob.hp_percent = true, 100 end
    t.attack_terrain = function()
        return function(_, id) if id > 10 then return true end end
    end
    local order = t.step(128, 0.125)
    assert(order.skip_ids)
    pack(t.world.mobs, 10, 1100, 6)
    local renewed = t.step(64, 0.125)
    assert(not renewed.skip_ids and renewed.version == order.version)
    local travel = t.step(64, 0.125)
    assert(travel.phase == "travel" and travel.x > 0 and t.direction == "right" and t.casts == 0)
end

-- 三只近怪均无弹道结果。慢拍或周期性丢失一拍观察，不能使它们长期挡住新目标。
for _, interval in ipairs({0.125, 0.6, 1.25, 2.97}) do
    local t = scenario()
    t.c.skills = {[2001004] = {level = 1, resource = {mpCon = 6, mad = 20}}}
    t.mobs(3, 0, 0)
    for _, mob in ipairs(t.world.mobs) do mob.can_fly = true end
    t.attack_terrain = function() return function(_, id) if id > 10 then return true end end end
    local order
    for i = 1, math.ceil(90 / interval) do
        if i == math.ceil(16 / interval) then pack(t.world.mobs, 10, 1100, 6) end
        t.world.monsters_complete = interval ~= 0.125 or i % 100 ~= 0
        order = t.step(1, interval)
        if order.phase == "travel" then break end
        assert(not t.skill and not t.direction)
    end
    assert(order.phase == "travel" and t.direction == "right" and t.casts == 0, interval)
end

-- 群攻按覆盖选怪，附近首战能原地打邻台。两者都可能在解禁后重新选择第一只。
for _, mode in ipairs({"area", "mixed", "adjacent"}) do
    local t
    if mode == "adjacent" then
        local two = {}
        for k, v in pairs(nav) do two[k] = v end
        two.platforms = {nav.platforms[1], {index = 2, left = 80, right = 300, open_left = false, open_right = false,
            segments = {80, 300, 80, 80}}}
        t = scenario(two)
        pack(t.world.mobs, 0, 100, 2, 80)
    else
        t = scenario()
        t.c.job = 100
        t.c.attack_profile = {weapon_id = 1322005, family = "mace", action_set = 1}
        t.c.skills = {[1001005] = {level = 1, resource = {damage = 72, hpCon = 8, mpCon = 6, mobCount = 6}}}
        if mode == "mixed" then t.c.skills[1001004] = {level = 1, resource = {damage = 108, mpCon = 6}} end
        t.world.inventory_info = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1322005}}}
        pack(t.world.mobs, 0, 34, 2)
    end
    pack(t.world.mobs, 10, 1100, 6)
    t.step(2, 0.125)
    assert(t.skill == (mode == "adjacent" and 2001005 or 1001005), mode .. ": " .. tostring(t.skill))
    local travel = t.step(254, 0.125)
    assert(travel.phase == "travel" and travel.x > 0 and t.direction == "right", mode)
end

-- 同区新刷的第三只也要有出手机会，不能在前两只之间无限轮回。
do
    local t = scenario()
    t.mobs(2, 6, 0)
    for _, mob in ipairs(t.world.mobs) do mob.hp_percent = 100 end
    t.step(128, 0.125)
    pack(t.world.mobs, 2, 168, 1)
    t.step(120, 0.125)
    assert(t.read(protocol.state_topic("combat")).value.target_id == 3 and t.skill)
end

-- 命中、实际扣蓝清除无进展记录；已离场或失活的对象不继承旧尝试记录。
for _, change in ipairs({"hit", "mp", "gone", "outside"}) do
    local t = scenario()
    t.mobs(2, 6, 0)
    local first, second = t.world.mobs[1], t.world.mobs[2]
    if change == "hit" then first.hp_percent = 100 end
    t.step(192, 0.125)
    if change == "hit" then first.hp_percent = 70
    elseif change == "mp" then t.c.mp = t.c.mp - 20
    elseif change == "gone" then second.active = false
    else second.x = 400 end
    t.step(4, 0.125)
    second.active, second.x = true, 124
    local restored = t.step((change == "hit" or change == "mp") and 124 or 52, 0.125)
    assert(restored.phase == "fight" and restored.skip_ids == "1", change)
    assert(t.read(protocol.state_topic("combat")).value.target_id == 2 and t.skill)
end

-- 跳过战斗当前报告的对象，而非移动上一拍的目标；到期后同区可重新选择。
local function report_blocked(t, id)
    local topic = protocol.state_topic("combat")
    local f = t.read(topic).value
    f.phase, f.target_id = "blocked", id
    t.publish(topic, f, 500)
    return t.step(1, 0.125)
end
do
    local t = scenario()
    t.mobs(2, 0, 0)
    t.step(2, 0.125)
    local order = report_blocked(t, 2)
    assert(order.skip_ids == "2")
    -- 第 64 拍恰好八秒。名单到期不能吞掉上一拍开始观察的另一只怪的掉血。
    t.step(62, 0.125)
    local mob = t.world.mobs[1]
    mob.object_id, mob.hp_percent = 3, 90
    assert(t.step(1, 0.125).skip_ids == "2" and t.skill)
    mob.hp_percent = 70
    local refreshed = t.step(1, 0.125)
    assert(t.read(protocol.state_topic("combat")).value.hits == 1)
    assert(not refreshed.skip_ids and refreshed.version == order.version)
    mob.active = false
    t.step(2, 0.125)
    assert(t.read(protocol.state_topic("combat")).value.target_id == 2 and t.skill)
end

-- 两只旧怪先后解禁；原路线不能放键重走，已观察一次的竞争者仍能在下一轮确认。
do
    local t = scenario()
    t.mobs(2, 6, 0)
    t.step(2, 0.125)
    report_blocked(t, 2)
    report_blocked(t, 1)
    t.mobs(0, 6, 0)
    local travel = t.step(10, 0.125)
    assert(travel.phase == "travel" and travel.skip_ids and t.direction == "right")
    local stops = t.stops
    -- 8.0 秒首次观察到左侧领先，8.375 秒恢复第一只，8.5 秒恢复第二只并确认改道。
    while t.now < 8.375 do
        t.c.x = t.c.x + 1
        if t.now == 7.875 then t.mobs(0, 2, 7) end
        assert(t.step(1, 0.125).version == travel.version)
    end
    assert(t.read(orders.TOPIC).value.skip_ids == "1" and t.stops == stops and t.direction == "right")
    local redirected = t.step(1, 0.125)
    assert(not redirected.skip_ids and redirected.reason == "better_field" and t.direction == "left")
end

-- 无候选不结束狩猎；刷新恢复，换图不沿用旧任务。
e = scenario(); assert(e.step(90).reason == "no_monsters" and e.status().state == "active")
e.mobs(0, 3, 0); assert(e.step(12).phase == "travel")
e.world.scene_generation = 9; e.step(2)
assert(e.status().reason == "map_changed" and not e.direction and not e.skill)

-- 没有脚下平台的怪群可引导转场；抵达真实站位后仍由同一组任务接战。
e = scenario()
pack(e.world.mobs, 1, 850, 2, 55)
for _, m in ipairs(e.world.mobs) do m.can_fly = true end
local airborne = e.step(24)
assert(airborne.phase == "travel" and airborne.platform == 1 and airborne.count == 2)
assert(airborne.y == 100 and e.direction == "right" and e.casts == 0)
e.c.x = airborne.x
assert(e.step(4).phase == "fight" and e.casts > 0)
e.world.mobs = {}
pack(e.world.mobs, 1, 850, 2, 55)
local after = e.casts
assert(e.step(36).reason == "no_reachable_field" and e.casts == after and not e.direction)
assert(e.moves == 1 and e.accepts == 1)
e.cancel()
assert(not e.direction and not e.skill)

-- 飞行怪在施法范围内但射线受阻：交由指挥临时跳过，不左右挪动试同一条弹道。
e = scenario()
e.c.skills = {[2001004] = {level = 1, resource = {mpCon = 6, mad = 20}}}
e.attack_terrain = function() return function() return false end end
pack(e.world.mobs, 0, 128, 1, 80)
e.world.mobs[1].can_fly = true
for _ = 1, 80 do
    e.step()
    assert(not e.direction and e.casts == 0)
end
assert(e.read(orders.TOPIC).value.reason == "no_reachable_field")
e.cancel()

-- 两个平台只有下跳一条路。连续未离地后，整片下层和它的刷怪点都不能再被反复派发。
local isolated = dofile("bot/test/fixtures/synthetic.lua").navigation
isolated.platforms, isolated.walls, isolated.ropes, isolated.terrain_right = {}, {}, {}, 800
for i, y in ipairs({100, 350}) do
    isolated.platforms[i] = {index = i, left = 0, right = 800, open_left = false, open_right = false,
        segments = {0, 800, y, y}}
end
for kind in pairs(isolated.candidates) do isolated.candidates[kind] = {} end
e = scenario(isolated, {{x = 600, y = 350}})
e.c.x = 200
pack(e.world.mobs, 1, 550, 3, 350)
local wait = e.step(120)
assert(wait.phase == "wait" and e.jumps == 2, "retry one grounded launch, then exclude the route")
assert(e.step(200).version == wait.version, "do not scout or reselect through a blocked edge")
for _ = 1, 1100 do
    if e.step().phase == "travel" then break end
end
assert(e.now >= 60 and e.read(orders.TOPIC).value.phase == "travel", "temporary block must expire even while waiting")

-- 挡路怪可在规划前就出现，也可在走向站位途中插入。清障不抢走路线或把主攻报为受阻。
for _, moving in ipairs({true, false}) do
    local run = scenario()
    pack(run.world.mobs, 10, 110, 1)
    local initial = run.step(4)
    run.c.x = -450
    if moving then run.step(2) end
    pack(run.world.mobs, 20, -300, 1)
    for _ = 1, 8 do
        assert(run.step().version == initial.version)
        local feedback = run.read(protocol.state_topic("combat")).value
        assert(feedback.tactic == "clear_path" and feedback.target_id == 21 and feedback.route_target_id == 11)
        if moving then assert(run.direction == "right") end
        assert(run.skill)
    end
    run.world.mobs[2] = nil
    assert(run.step(3).version == initial.version and run.direction == "right")
    assert(run.read(protocol.state_topic("movement")).value.target_id == 11)
    run.cancel()
end

-- 交战中从原平台被击落，不沿着新平台横穿去追够不到的旧目标。
do
    local fallen = scenario(isolated)
    fallen.c.x = 200
    pack(fallen.world.mobs, 10, 315, 2, 100)
    assert(fallen.step(4).platform == 1 and fallen.skill)
    fallen.c.on_ground = false
    fallen.step(3)
    fallen.c.on_ground, fallen.c.y = true, 350
    pack(fallen.world.mobs, 20, 340, 1, 350)
    local recovered = fallen.step(6)
    assert(recovered.platform == 2 and recovered.phase == "fight" and fallen.skill)
    assert(fallen.accepts == 1 and fallen.moves == 1)
end

-- 地形不变，只有原始门记录使上层可达。入口、出口名称无约定；中间层既是落点又是下一段入口。
local tower = dofile("bot/test/fixtures/synthetic.lua").navigation
tower.platforms, tower.walls, tower.ropes, tower.terrain_right = {}, {}, {}, 800
for i, y in ipairs({100, -250, -600}) do
    tower.platforms[i] = {index = i, left = 0, right = 800, open_left = false, open_right = false,
        segments = {0, 800, y, y}}
end
for kind in pairs(tower.candidates) do tower.candidates[kind] = {} end
e = scenario(tower)
e.c.x = 200
pack(e.world.mobs, 50, 340, 3, -600)
assert(e.step(40).reason == "no_reachable_field" and e.casts == 0)
e.world.mobs = {}
assert(e.step(14).reason == "no_monsters", "refresh the wait reason even while staying put")

e = scenario(tower)
e.c.x = 200
e.scene().terrain.portals = {
    {index=9, name="roof", type=1, x=200, y=-605, target_map_id=999999999, target_name=""},
    {index=0, name="stairs", type=2, x=200, y=99, target_map_id=1, target_name="mid"},
    {index=4, name="mid", type=1, x=200, y=-251, target_map_id=1, target_name="roof"},
}
pack(e.world.mobs, 50, 340, 3, -600)
local presses = {}
for _ = 1, 100 do
    e.step()
    if e.direction == "up" then
        assert(e.casts == 0 and #presses < 2)
        presses[#presses + 1] = e.now
        e.c.y = e.c.y - 350
    elseif e.casts > 0 then break end
end
assert(#presses == 2 and presses[2] - presses[1] >= 1.2)
assert(e.c.y == -600 and e.casts > 0 and e.accepts == 1 and e.moves == 1 and e.status().state == "active")
e.cancel()
assert(not e.direction and not e.skill)
-- 不把当时的对象号当作名单。没有主攻时不清别的怪，等同类换实例后原任务继续。
e = scenario(nil, nil, "100101,130101")
e.mobs(2, 2, 8)
for _, monster in ipairs(e.world.mobs) do monster.template_id = 100100 end
assert(e.step(70).reason == "no_matching_monsters" and e.casts == 0 and not e.direction)
e.world.mobs[3].template_id, e.world.mobs[4].template_id = 100101, 130101
local preferred = e.step(14)
assert(preferred.phase == "travel" and preferred.count == 2 and e.direction == "right")
assert(e.attack.template_id == 100100, "along the route, a different type may be cleared")
e.c.x = 950
assert(e.step(13).phase == "fight" and e.read(protocol.state_topic("combat")).value.target_id == 11)
local before = e.casts
e.mobs(0, 1, 7)
for _, monster in ipairs(e.world.mobs) do monster.template_id = 100100 end
assert(e.step(40).reason == "no_matching_monsters" and e.casts == before)
e.world.mobs[1].object_id, e.world.mobs[1].template_id = 9999, 100101
assert(e.step(23).phase == "fight" and e.attack.target_id == 9999 and e.attack.template_id == 100101)
assert(e.accepts == 1 and e.moves == 1 and e.casts > before)
e.cancel()
assert(not e.direction and not e.skill)

-- 只去目标类型的刷点探查。静态记录永远不算活怪；无类型记录不可猜。
local scout_map = dofile("bot/test/fixtures/synthetic.lua").navigation
scout_map.platforms = {}
for index, y in ipairs({100, 310, 520}) do
    scout_map.platforms[index] = {index=index,left=0,right=800,open_left=true,open_right=true,segments={0,800,y,y}}
end
scout_map.walls, scout_map.ropes, scout_map.terrain_right = {}, {}, 800
for k in pairs(scout_map.candidates) do scout_map.candidates[k] = {} end
e = scenario(scout_map, {{x=25,y=310,template_id=100100}, {x=10,y=310}, {x=610,y=520,template_id=100101}}, "100101")
e.c.x = 60
local scout = e.step(80)
assert(scout.phase == "scout" and scout.x == 610 and scout.y == 520 and e.casts == 0)
e.cancel()
-- 同一次 Hunt 经认领、定位、补位、回到主区和租约失效，不反复接单。
do
    local band = require("lib.hunt.band")
    local session = scenario()
    session.c.party = {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    session.mobs(1, 0, 0)
    local initial = session.step(3)
    assert(session.casts > 0 and not initial.scope_seq)
    local assignment = {request_id = initial.request_id, goal_id = initial.goal_id, map_id = initial.map_id,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        scene_generation = initial.scene_generation, terrain_left = -2200, terrain_right = 2200,
        generation = 1, phase = "hold", x_min = 0, x_max = 0, x_max_inclusive = false,
        assist_px = 0, scope_seq = 1, revision = 1, deadline = 8}
    session.publish(band.TOPIC, assignment, 9000)
    assert(session.step(2).reason == "coord_hold" and not session.skill and not session.direction)
    local paused = session.read(protocol.state_topic("movement")).value
    assert(paused.phase == "paused" and paused.scope_seq == 1 and paused.applied_version == paused.hunt_version)
    assignment.phase, assignment.x_min, assignment.assist_px = "active", -2200, 20
    assignment.revision, assignment.scope_seq = 2, 2
    session.publish(band.TOPIC, assignment, 9000)
    local entry = session.step(3)
    assert(entry.coord_entry and entry.x < 0 and session.direction == "left" and not session.skill)
    session.c.x = -135
    session.world.mobs = {}
    pack(session.world.mobs, 50, -5, 1) -- x=7：另一边切线附近的唯一目标
    local edge = session.step(29)
    assert(edge.target_scope == "edge" and edge.phase == "fight" and session.attack.target_id == 51)
    assignment.revision, assignment.deadline = 3, 11
    session.publish(band.TOPIC, assignment, 9000)
    assert(session.step(3).version == edge.version, "renewal does not restart combat")
    assert(session.read(protocol.state_topic("movement")).value.coord_revision == 3)
    pack(session.world.mobs, 60, -1100, 1)
    local home = session.step(13)
    assert(home.target_scope == "primary" and home.x < 0 and session.direction == "left")
    -- 移动比指挥先读到换队，即使旧计划还没过期也不再向旧区移动。
    session.c.party.id = 43
    session.move_only()
    assert(not session.direction and session.read(protocol.state_topic("movement")).value.reason == "coord_scope_changed")
    session.c.party.id = 42
    session.real_now = 12 -- 活动时钟尚未到期，实际时钟已跨过截止。
    session.c.x = -35 -- 右区目标已在附近窗口内，解除后可以选。
    session.mobs(1, 0, 0)
    local before_release = session.casts
    local independent = session.step(4)
    assert(not independent.scope_seq and independent.reason == "nearby" and session.casts > before_release)
    assert(session.accepts == 1 and session.moves == 1 and initial.goal_id == independent.goal_id)
    session.cancel()
    assert(not session.direction and not session.skill)
end

-- 同一份建议穿过调度、移动和战斗。跨线时保持接战，当前群清空后可继续向区外转场。
for _, platform in ipairs({false, true}) do
    local session = scenario()
    session.c.party = {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    session.c.x = -30
    session.mobs(1, 0, 0)
    local initial = session.step(3)
    local lease = {request_id = initial.request_id, goal_id = initial.goal_id, map_id = 1,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        scene_generation = 8, phase = "active", advisory = true, scope_seq = 2, revision = 2, deadline = 8}
    if platform then
        lease.platforms, lease.terrain_version = "1:-2200:0", require("lib.hunt.geometry").version(nav)
    else
        lease.x_min, lease.x_max, lease.x_max_inclusive, lease.assist_px = -2200, 0, false, 20
    end
    local topic = require("lib.hunt.band").TOPIC
    session.publish(topic, lease, 9000)
    local nearby = session.step(4)
    assert(nearby.phase == "fight" and not nearby.target_scope and not nearby.coord_entry and session.skill)
    assert(session.attack.target_id == 1 and nearby.region_right > 112)
    session.c.x, lease.revision = 30, 3
    session.publish(topic, lease, 9000)
    assert(session.step(5).version == nearby.version and session.skill and not session.direction)
    for _, role in ipairs({"movement", "combat"}) do
        local report = session.read(protocol.state_topic(role)).value
        assert(report.scope_seq == 2 and report.coord_revision == 3 and report.hunt_version == nearby.version)
        if role == "movement" then assert(report.applied_version == nearby.version) end
    end
    session.mobs(0, 3, 0)
    local travel = session.step(30)
    assert(travel.phase == "travel" and travel.x > 0 and session.direction == "right" and not travel.coord_entry)
    session.real_now = 10
    session.mobs(1, 0, 0)
    assert(not session.step(4).scope_seq and session.skill and session.moves == 1 and session.accepts == 1)
    session.cancel()
end

-- 连续慢拍会重建指挥运行态，但同一租约的连续空场只上报一次。新分区需重新记录。
do
    local session = scenario()
    session.c.party = {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    local initial = session.step(3)
    local lease = {request_id = initial.request_id, goal_id = initial.goal_id, map_id = 1,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        scene_generation = 8, phase = "active", advisory = true, x_min = -2200, x_max = 0, assist_px = 20}
    local event, empty = session.event, 0
    function session.event(topic, value, options)
        if topic == "hunt.advisory" and value.reason == "no_field" then empty = empty + 1 end
        return event(topic, value, options)
    end
    for i = 1, 2 do
        lease.scope_seq, lease.revision, lease.deadline = i, i, session.now + 8
        session.publish(require("lib.hunt.band").TOPIC, lease, 9000)
        session.step(3)
        session.step(9, 0.55)
        assert(empty == i)
    end
    session.cancel()
end

-- 在切线内 14px 处被推 80px。实际执行体允许提前 12px 刹停，同向再推仍应留在区内。
do
    local session = scenario()
    session.c.party = {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    session.c.x, session.face = -14, "left"
    pack(session.world.mobs, 0, -175, 1)
    local initial = session.step(3)
    local assignment = {request_id = initial.request_id, goal_id = initial.goal_id, map_id = 1,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        scene_generation = 8, phase = "active", scope_seq = 1, revision = 1, deadline = 8,
        platforms = "1:-800:0", terrain_version = require("lib.hunt.geometry").version(nav)}
    session.publish(require("lib.hunt.band").TOPIC, assignment, 9000)
    assert(session.step(4).phase == "fight" and session.skill)
    session.c.x, session.c.on_ground = 20, false
    assert(session.step(2).phase == "paused" and not session.skill)
    session.c.x, session.c.on_ground = 66, true
    local recovery = session.step(3)
    assert(recovery.coord_entry and session.direction == "left" and not session.skill)
    while session.c.x > recovery.x + 12 do
        assert(session.step(1, 0.05).coord_entry and session.direction == "left" and not session.skill)
        session.c.x = math.max(session.c.x - 6, recovery.x + 12)
    end
    assert(session.step(4).phase == "fight" and session.skill)
    session.c.x = session.c.x + 80
    assert(not session.step(2).coord_entry and session.skill, "同向位移不能再次越界")
    session.cancel()
    assert(not session.direction and not session.skill)
end

-- 上下重叠的平台。未落到指定层时即使同 X 可打也不出手，移动独立拒绝越层站位。
do
    local band = require("lib.hunt.band")
    local session = scenario(scout_map)
    session.c.party = {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    session.c.x = 120
    pack(session.world.mobs, 0, 200, 1, 100)
    pack(session.world.mobs, 10, 200, 1, 310)
    local initial = session.step(4)
    assert(session.skill)
    local assignment = {request_id = initial.request_id, goal_id = initial.goal_id, map_id = initial.map_id,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        scene_generation = initial.scene_generation, phase = "hold", scope_seq = 1, revision = 1, deadline = 8}
    session.publish(band.TOPIC, assignment, 9000)
    assert(session.step(2).reason == "coord_hold" and not session.skill and not session.direction)
    assignment.phase, assignment.scope_seq, assignment.revision = "active", 2, 2
    assignment.platforms, assignment.terrain_version = "2:80:600", require("lib.hunt.geometry").version(scout_map)
    session.publish(band.TOPIC, assignment, 9000)
    local entry = session.step(2)
    assert(entry.coord_entry and entry.y == 310 and not session.skill)
    session.c.y, session.c.on_ground = 200, false
    assert(session.step(3).coord_entry and not session.skill)
    session.c.y, session.c.on_ground = 310, true
    assert(session.step(5).phase == "fight" and session.attack.target_id == 11 and session.skill)
    local position = session.read(protocol.state_topic("combat")).value
    position.phase, position.x, position.y = "positioning", 250, 310
    session.world.mobs[2].y = 100
    session.publish(protocol.state_topic("combat"), position, 500)
    session.move_only()
    assert(session.read(protocol.state_topic("movement")).value.reason == "awaiting_position" and not session.direction)
    session.world.mobs[2].y = 310
    position.y = 100
    session.publish(protocol.state_topic("combat"), position, 500)
    session.move_only()
    assert(session.read(protocol.state_topic("movement")).value.reason == "stance_outside_band" and not session.direction)
    session.c.y = 100
    session.fight_only()
    assert(not session.skill)
    session.cancel()
    assert(not session.direction and not session.skill and session.accepts == 1 and session.moves == 1)
end

-- 复帧后不能沿用过期分区，也不能越过仍有效的队伍停手请求。
do
    local band = require("lib.hunt.band")
    local session = scenario()
    session.c.party = {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    session.mobs(1, 0, 0)
    local initial = session.step(4)
    local hold = {request_id = initial.request_id, goal_id = initial.goal_id, map_id = initial.map_id,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        scene_generation = initial.scene_generation, phase = "hold", scope_seq = 5, revision = 1, deadline = 8}
    session.publish(band.TOPIC, hold, 9000)
    local first = session.step(1, 2.9759868)
    assert(first.reason == "executor_recheck" and first.scope_seq == 5 and not session.skill and not session.direction)
    assert(session.step(2).reason == "coord_hold" and not session.skill and not session.direction)
    local paused = session.step(1, 40)
    assert(paused.reason == "executor_recheck" and not paused.scope_seq and not session.skill and not session.direction)
    local resumed = session.step(3)
    assert(not resumed.scope_seq and resumed.phase == "fight" and session.skill)
end
print("hunt integration tests passed")
