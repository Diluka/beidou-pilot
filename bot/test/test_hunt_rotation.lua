-- 经正式共享事实编解码、指挥器、站位搜索和探路，只替换现场、时钟与执行反馈。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local band = require("lib.hunt.band")
local cells = require("lib.hunt.cells")
local geometry = require("lib.hunt.geometry")
local heat = require("lib.hunt.heat")
local handler = require("lib.agent.hunt_handler")
local protocol = require("lib.agent.protocol")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.terrain_left, nav.terrain_right, nav.platforms, nav.ropes, nav.walls = -1800, 1800, {}, {}, {}
for k in pairs(nav.candidates) do nav.candidates[k] = {} end
for i, y in ipairs({100, 350, -600}) do
    nav.platforms[i] = {index = i, left = -1800, right = 1800, open_left = true, open_right = true,
        segments = {-1800, 1800, y, y}}
end

local function scenario()
    local c = {id = 7, x = 0, y = 100, hp = 100, max_hp = 100, on_ground = true, magic_origin_is_caster = true,
        level = 25, job = 200, mp = 60, skills_complete = true,
        skills = {[2001005] = {level = 20, resource = {mpCon = 20, mad = 40}}},
        party = {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}}
    local goal = {id = "goal", tasks = {"move", "combat"}, spec = {request_id = "hunt", map_id = 1, character_id = 7,
        scene_generation = 8, hp_floor = 0.3, mob_ids = "10"}}
    handler.start(goal)
    local world = {character = c, mobs = {}, monsters_complete = true, map_id = 1, scene_generation = 8, ready = true}
    for i, x in ipairs({1020, 1030, 1040, 1050, -1120, -980}) do
        local y = i == 6 and -600 or 100 -- 未连通的上层收益再高也不应入选。
        world.mobs[i] = {object_id = i, template_id = 10, x = x, y = y,
            attack_rect = {left = x-15, right = x+15, top = y-40, bottom = y}}
    end
    local players = {players_complete = true, players = {}}
    local data = {status = "available", navigation = nav, monster_spawns = {
        {x = 100, y = 350, template_id = 10}, {x = 1100, y = 350, template_id = 10}}}
    local env = {now = 100, real_now = 100, controller = "owner", character = c, reads = 0, world = world,
        observe = function() return world end, event = function() end, players = function() return players end,
        scene = function() return {terrain = data} end, movement = function() return {max_speed = 125} end}
    local order, fact
    function env.read(topic)
        if topic == band.TOPIC then return env.assignment and {value = env.assignment} end
        if topic == "agent.hunt.scene" then
            if env.inactive then return end
            return {session_id = env.owner or "owner", scope = "scene", value = {
                run_id = env.run or "owner:1", request_id = "hunt", character_id = 7, map_id = 1,
                generation = 8, terrain_version = geometry.version(nav), start = env.start or 20,
                observed_at = env.heartbeat or env.real_now}}
        end
        if topic == "agent.hunt.heat" then env.reads = env.reads + 1; return fact end
        local moving = topic == "agent.state.movement"
        return {value = {request_id = "hunt", goal_id = "goal", task_id = moving and "move" or "combat",
            hunt_version = order.version, can_redirect = true, phase = moving and "executing" or "area_empty"}}
    end
    function env.publish(_, value) order = value; return true end
    function env.step()
        env.now, env.real_now = env.now + 0.51, env.real_now + 0.51
        assert(not handler.update(goal, env))
        return order
    end
    function env.select()
        assert(env.step().reason == "nearby")
        assert(env.step().version == 1) -- 不抢在空区复核前转场。
        return env.step()
    end
    env.identity = {run_id = "owner:1", request_id = "hunt", character_id = 7, map_id = 1,
        generation = 8, terrain_version = geometry.version(nav), level = 25, party_id = 42, party_generation = 6}
    -- 右侧怪多、总经验多，但左侧单位有效时间的实收更高。样本在接战脚点，不在怪物格。
    env.map = {from_ms = 0, to_ms = 80000, other_players = "none", party_relation = "unknown",
        exp_sharing = "unknown", cells = {
            {1, 600, 900, 30000, 90, 30000, 0, 30000, 150000, 77000, 77000, 79000, 10000, 80000, 20000, 70000},
            {1, -900, -600, 12000, 60, 12000, 6, 30000, 30000, 62000, 62000, 79000, 10000, 10000, 20000, 20000},
            {3, -900, -600, 15000, 900, 15000, 0, 30000, 30000, 75000, 75000, 79000, 10000, 10000, 20000, 20000},
        }}
    function env.share()
        local function publish(topic, value, ttl, scope)
            assert(topic == "agent.hunt.heat" and scope == "scene" and ttl <= 7000)
            assert(protocol.flat(value) and #require("lib.io").encode(value) <= 1024)
            fact = {session_id = "owner", value = value, scope = scope}
            return true
        end
        heat.share({tick = {time = env.real_now}, shared = {publish = publish}}, env.identity, env.map)
        assert(fact)
    end
    return env
end

local baseline = scenario().select()
assert(baseline.x > 0 and baseline.count == 4)
-- 回放同一场景两段领取经验的站位，复用正式分格、窗口和摘要，不靠手填收益率。
do
    local replay = scenario()
    local grid = cells.grid(nav)
    local right, left = cells.at(grid, 1, 750).id, cells.at(grid, 1, -800).id
    local frame = {grid = grid, context = cells.context(replay.character, replay.players()),
        counts = {[right] = 4, [left] = 1}}
    local state
    for second = 0, 43 do
        frame.actor = second <= 30 and right or left
        local point = {run = replay.identity.run_id, phase = "fight", elapsed_ms = second * 1000,
            hp = 100, level = 25, exp = second <= 30 and 2 * second or 60 + (second - 31) * 4}
        state = heat.observe(state, point, frame)
    end
    local _, summary = heat.snapshot(state)
    replay.map = summary
    replay.share()
    assert(replay.select().x < 0)
end
local e = scenario()
e.share()
local preferred = e.select()
assert(preferred.x < 0 and preferred.y == 100 and preferred.count == 1 and preferred.selection_basis == "exp_yield")
assert(e.step().version == preferred.version and e.reads == 1)
assert(e.step().version == preferred.version, "不被原来怪更多的窗口立刻拉回")
e.character.hp = 32
assert(e.step().x > 0, "同一份快照也要按当前 HP 余量重新检查站位风险")

-- 同请求重开 metrics，旧站位的风险既不能从 1 秒缓存恢复，也不能从仍存活的 7 秒事实恢复。
do
    local s = scenario()
    s.share()
    local order = s.select()
    assert(order.x < 0)
    s.run, s.start, s.character.hp = "owner:2", s.real_now, 32
    assert(s.step().version == order.version and s.reads == 1)
    -- 还原余量，确认新轮无图时按原本怪群比较重新选场。
    s.character.hp = 100
    assert(s.step().x > 0 and s.reads >= 2)
end

for _, alter in ipairs({
    function(s) s.inactive = true end,
    function(s) s.owner = "old" end,
    function(s) s.heartbeat = 99 end,
    function(s) s.heartbeat = 102 end,
    function(s) s.run = "owner:2" end,
    function(s) s.identity.generation = 9 end,
    function(s) s.identity.request_id = "old" end,
    function(s) s.identity.character_id = 8 end,
    function(s) s.identity.level = 24 end,
    function(s) s.identity.party_generation = 5 end,
    function(s) s.identity.scope_seq = 1 end,
    function(s) s.map.exp_sharing = "confirmed" end,
    function(s) s.identity.terrain_version = "t1-ffffffff" end,
    function(s) s.map.cells[2][4] = 1000 end, -- 一次奖励造成的虚高
    function(s) s.map.cells[1][4] = 0 end, -- 未知基准不能按零处理
    function(s) s.map.cells[2][6] = 0 end, -- 承压缺测
    function(s) s.map.cells[2][7] = 200 end, -- 站位危险
    function(s) s.map.cells[2][10] = 10000 end, -- 经验过期
    function(s) s.map.cells[2][11] = 10000 end, -- HP 过期
    function(s) s.players().players_complete = false end,
    function(s) s.players().players = {{character_id = 9}} end,
    function(s)
        s.players().players = {{character_id = 9}}
        s.map.other_players, s.map.party_relation = "seen", "teammate"
    end,
}) do
    local s = scenario()
    alter(s)
    s.share()
    assert(s.select().x == baseline.x)
end
local stale = scenario()
stale.share()
stale.real_now = stale.real_now + 8
assert(stale.select().x == baseline.x)

for _, left in ipairs({-1800, -200}) do
    local s = scenario()
    s.players().players = {{character_id = 8}}
    s.map.other_players, s.map.party_relation = "seen", "teammate"
    s.assignment = {goal_id = "goal", request_id = "hunt", map_id = 1, scene_generation = 8, scope_seq = 1,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8", phase = "active", deadline = 150,
        terrain_left = -1800, x_min = left, x_max = 1800, x_max_inclusive = true, assist_px = 20}
    assert(s.step().reason == "nearby")
    s.identity.scope_seq = 1
    s.share()
    s.step()
    local order = s.step()
    assert(order.scope_seq == 1 and order.target_scope == "primary" and (order.x < 0) == (left == -1800))
end

-- 建议仍沿用同租约的实收和风险证据；不因解除硬边界而丢掉热力快照。
do
    local s = scenario()
    s.assignment = {goal_id = "goal", request_id = "hunt", map_id = 1, scene_generation = 8, scope_seq = 1,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8", phase = "active", deadline = 150,
        x_min = 0, x_max = 1800, x_max_inclusive = true, advisory = true}
    assert(s.step().reason == "nearby")
    s.identity.scope_seq = 1
    s.share()
    s.step()
    local order = s.step()
    assert(order.scope_seq == 1 and not order.target_scope and order.selection_basis == "exp_yield" and order.x < 0)
    s.character.hp = 32
    assert(s.step().x > 0)
end

-- 探路也先比较收益；近处密度明显上升不能盖过远处已观测的更高实收率。
do
    local s = scenario()
    s.world.mobs = {}
    s.map.cells = {
        {2, 0, 200, 12000, 20, 12000, 0, 30000, 40000, 77000, 77000, 80000, 10000, 40000, 20000, 0},
        {2, 1000, 1200, 12000, 50, 12000, 0, 30000, 0, 62000, 62000, 80000, 10000, 0, 20000, 0},
    }
    s.share()
    assert(s.select().phase == "wait")
    for _ = 1, 3 do s.step() end
    local probe = s.step()
    assert(probe.phase == "scout" and probe.x == 1100 and probe.selection_basis == "exp_yield")
end
-- 只允许相邻两桶充分覆盖的密度上升改变既有探路顺序；缺样不能当成从零增长。
for _, previous in ipairs({0, 20000}) do
    local s = scenario()
    s.world.mobs = {}
    s.map.cells = {{2, 1000, 1200, 0, 0, 15000, 9, 30000, 40000, 0, 78000, 80000,
        10000, 40000, previous, 0}}
    s.share()
    assert(s.select().phase == "wait")
    for _ = 1, 3 do s.step() end
    local probe = s.step()
    assert(probe.phase == "scout" and probe.x == (previous == 0 and 100 or 1100))
    assert((probe.selection_basis == "density_probe") == (previous > 0))
    if previous > 0 then
        s.character.hp = 32
        assert(s.step().phase == "wait", "探路途中也要避开当前无法承受的站位")
    end
end
print("hunt rotation ok")
