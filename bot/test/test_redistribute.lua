-- 一张普通地形，用原 Hunt 指挥、战场扫描和双向寻路；仅替换时钟、同伴读数与执行反馈。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local handler = require("lib.agent.hunt_handler")
local field_view = require("lib.hunt.field_view")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.terrain_left, nav.terrain_right, nav.ropes, nav.walls = -1600, 1600, {}, {}
nav.platforms =
    { { index = 1, left = -1600, right = 1600, segments = { -1600, 1600, 100, 100 }, open_left = true, open_right = true } }
for k in pairs(nav.candidates) do
    nav.candidates[k] = {}
end
local function run(id, x)
    local c = {
        id = 8,
        x = 0,
        y = 100,
        on_ground = true,
        on_rope = false,
        job = 200,
        hp = 100,
        max_hp = 100,
        mp = 80,
        magic_origin_is_caster = true,
        buffs_status = "ok",
        buffs = {},
        movement = { max_speed = 125, max_jump_height = 75 },
        skills_complete = true,
        skills = { [2001005] = { level = 20, resource = { mpCon = 20, mad = 40 } } },
    }
    c.id, c.x = id or 8, x or 0
    local world = { map_id = 1, scene_generation = 2, ready = true, character = c, monsters_complete = true }
    local goal = {
        id = "g",
        tasks = { "move", "fight" },
        spec = { request_id = "r", character_id = c.id, map_id = 1, scene_generation = 2, hp_floor = 0.4 },
    }
    handler.start(goal)
    local order, seq = nil, 1
    local peer = {
        x = 0,
        y = 100,
        platform = 1,
        session_id = "a",
        intent = { phase = "arrived", platform = 1, left = -200, right = 200, eta_ms = 0, damage = 1, heal = 0, version = 1 },
    }
    local e = {
        now = 0,
        real_now = 0,
        character = c,
        world = world,
        controller = "self",
        peer = peer,
        redirect = true,
        active = true,
        observe = function() return world end,
        scene = function() return { terrain = { status = "available", navigation = nav } } end,
        movement = function() return c.movement end,
        publish = function(_, v)
            order = v
            return true
        end,
    }
    function e.event(topic, value)
        if topic == "hunt.contribution" then e.last = value end
        if topic == "hunt.advisory" then e.comparison = value end
    end
    function e.read(topic)
        if topic == "agent.coord.assignment" then return e.lease and { value = e.lease } end
        if not order or topic ~= "agent.state.movement" and topic ~= "agent.state.combat" then return end
        local moving = topic == "agent.state.movement"
        return {
            value = {
                request_id = "r",
                goal_id = "g",
                task_id = moving and "move" or "fight",
                hunt_version = order.version,
                phase = moving and (e.arrived and "arrived" or "executing") or e.phase or "engaged",
                can_redirect = e.redirect,
            },
        }
    end
    field_view.read = function()
        if not e.active then return end
        peer.sequence, peer.observed_ms, peer.expires_ms = seq, 1000 * e.now, 1000 * e.now + 2000
        if e.peers then
            for _, p in pairs(e.peers) do
                p.sequence, p.observed_ms, p.expires_ms = seq, 1000 * e.now, 1000 * e.now + 2000
            end
        end
        return { wall = 1000 * e.now, sequence = seq, peers = e.peers or { ["7"] = peer } }
    end
    function e.mobs(here, there, x)
        world.mobs = {}
        local function add(id, p)
            table.insert(
                world.mobs,
                {
                    active = true,
                    object_id = id,
                    x = p,
                    y = 100,
                    template_id = 11,
                    can_fly = false,
                    attack_rect = { left = p - 12, right = p + 12, top = 50, bottom = 100 },
                }
            )
        end
        for i = 1, here do
            add(i, -100 - i * 4)
        end
        for i = 1, there do
            add(10 + i, (x or 510) + i * 3)
        end
    end
    function e.step(dt, same)
        e.now = e.now + (dt or 0.55)
        e.real_now = e.now
        if not same then seq = seq + 1 end
        assert(not handler.update(goal, e))
        return order
    end
    e.mobs(1, 7)
    assert(e.step().reason == "nearby")
    return e
end
local e = run()
assert(e.step().version == 1 and e.last.reason == "confirm_backlog")
assert(e.step(nil, true).version == 1, "同一条意向不凑成两次稳定证据")
local shift = e.step()
assert(shift.reason == "marginal_gain" and shift.version == 2 and shift.x > 0)
assert(e.last.covered == 1 and e.last.remaining == 0 and e.last.new_remaining == 7 and e.last.new_back_ms > 0)
-- 在途热点变空而原区重新积压，按新怪位置返回，不能照着旧起点走。
e.character.x = 210
e.mobs(5, 0)
assert(e.step().version == 2)
local back = e.step()
assert(back.selection_basis == "return_demand" and back.region_left < 0 and (not back.x or back.x ~= 0))
-- 保留原行动的对照：没有接替、已有人赶去、绕路、单样本反转，或处于关键动作。
for _, mode in ipairs({ "alone", "far", "covered", "owner", "critical", "late", "low", "different" }) do
    local t = run()
    if mode == "alone" then
        t.active = false
    elseif mode == "far" then
        t.mobs(1, 7, 1450)
    elseif mode == "covered" then
        t.peer.intent.left, t.peer.intent.right, t.peer.x = 350, 750, 510
    elseif mode == "owner" then
        t.peer.x = 150
    elseif mode == "critical" then
        t.redirect = false
    elseif mode == "low" then
        t.mobs(1, 2)
    end
    for i = 1, 6 do
        if mode == "different" then t.peer.session_id = tostring(i) end
        assert(t.step(mode == "late" and 3 or nil).version == 1, mode)
    end
end
local t = run()
for i = 1, 8 do
    t.mobs(1, i % 2 == 0 and 7 or 1)
    assert(t.step().version == 1, "交替热点不能累积")
end
t.active = false
assert(t.step().version == 1)
t.active = true
assert(t.step().version == 1)
assert(t.step().reason == "marginal_gain")
-- 同一目标从三端各自窗口看，中心不同，不允许轮流换位后全体退出。
local function group(xs)
    local shifted = 0
    for i = 1, 3 do
        local actor = run(i, (i - 1) * 40)
        actor.character.x, actor.peers = xs[i], {}
        for j = 1, 3 do
            if i ~= j then
                actor.peers[tostring(j)] = {
                    x = xs[j],
                    y = 100,
                    platform = 1,
                    session_id = "s" .. j,
                    intent = {
                        phase = "arrived",
                        platform = 1,
                        left = (j - 1) * 40 - 200,
                        right = (j - 1) * 40 + 200,
                        eta_ms = 0,
                        damage = 1,
                        heal = 0,
                        version = 1,
                    },
                }
            end
        end
        actor.step(1)
        if actor.step(1).reason == "marginal_gain" then shifted = shifted + 1 end
    end
    assert(shifted == 1, shifted)
end
group({ 40, 80, 0 })
group({ 0, 0, 0 })
group({ 80, 0, 40 })
-- 两处窗口路程相近，队友已覆盖右侧时不能为建议抢同一只怪；同伴未投入时允许破平。
for _, covered in ipairs({ false, true }) do
    local t = run()
    t.character.party = { status = "joined", id = 42, generation = 6, member_ids = { 7, 8 } }
    t.lease = {
        goal_id = "g", request_id = "r", map_id = 1, scene_generation = 2, character_id = 8,
        party_id = 42, party_generation = 6, participants = "7,8", phase = "active", deadline = 8,
        scope_seq = 2, advisory = true, x_min = 0, x_max = 1600, x_max_inclusive = true,
    }
    t.phase = "area_empty"
    t.mobs(1, 1, 570)
    local left = t.world.mobs[1]
    left.x, left.attack_rect.left, left.attack_rect.right = -560, -572, -548
    if covered then t.peer.x, t.peer.intent.left, t.peer.intent.right = 570, 370, 770 end
    local read, publish, predictions = t.read, t.publish, {}
    function t.read(topic)
        if topic == "agent.hunt.scene" then return { session_id = "self", value = { request_id = "r" } } end
        return read(topic)
    end
    function t.publish(topic, value)
        if topic ~= "agent.hunt.verdict" then return publish(topic, value) end
        predictions[#predictions + 1] = value
        return true
    end
    assert(t.step().reason == "nearby")
    t.step()
    local order = t.step()
    assert(order.phase == "travel" and t.comparison.available and not t.comparison.matched)
    assert((order.x < 0) == covered and t.comparison.reason == (covered and "team_evidence" or "tie_break"))
    if covered then
        assert(#predictions == 1 and predictions[1].left == order.region_left)
    else
        assert(#predictions == 0, "改去右侧后不得把左侧的保留预测记在新指令上")
    end
end
-- 不按未扣贡献的原始怪数抢回已饱和窗口。收到另一端先到时即使有热力也重评。
for _, incoming in ipairs({ false, true }) do
    local t = run()
    t.mobs(1, 7, 760)
    t.step(1)
    assert(t.step(1).reason == "marginal_gain")
    t.peer.intent.damage = 6
    local rotation = require("lib.hunt.rotation")
    local at = rotation.at
    if incoming then
        t.peer.x, t.peer.intent.left, t.peer.intent.right = 750, 570, 970
        t.mobs(1, 6, 760)
        rotation.at = function() return { rate = 1 } end
    else
        t.mobs(6, 1, 760)
    end
    local order
    for i = 1, 7 do
        t.character.x = i * (incoming and 55 or 60)
        order = t.step()
        if order.version ~= 2 then break end
    end
    rotation.at = at
    if incoming then
        assert(order.reason == "return_demand", order.reason)
    else
        assert(order.version == 2, order.reason)
    end
end
-- 新区有六只，但已有队友能处理五只，剩余一只不值得折返。覆盖撤走后允许再评估。
do
    local a = run()
    a.mobs(1, 7, 760)
    a.step(1)
    assert(a.step(1).reason == "marginal_gain")
    a.character.x = 320
    a.peer.intent.damage = 5
    a.mobs(6, 1, 760)
    for _ = 1, 7 do
        assert(a.step().version == 2, "不能只识别全满窗口而忽略部分覆盖")
    end
    assert(a.last.new_remaining == 1 and a.last.new_covered == 5 and a.last.gain_ms <= 2000)
    a.character.buffs_status = "unavailable"
    for _ = 1, 3 do
        assert(a.step().version == 2, "返程报价缺样时也不能抹掉同伴投入")
    end
    a.character.buffs_status = "ok"
    a.active = false
    assert(a.step().version == 2 and a.last.reason == "confirm_backlog")
    assert(a.step().reason == "better_field" and a.last.reason == "redistribute")
end
-- 队友已覆盖近处单怪：它不能遮住中途出现的两只，也不能替中群凑一次确认。
do
    local a = run()
    a.phase = "area_empty"
    a.mobs(0, 2, 1497)
    a.step()
    local far = a.step()
    assert(far.phase == "travel" and far.x > 1000)
    a.phase = nil
    local distant = a.world.mobs
    a.mobs(1, 2, 697)
    for i, mob in ipairs(distant) do
        a.world.mobs[i + 1].object_id = 20 + i
        table.insert(a.world.mobs, mob)
    end
    assert(a.step().version == far.version)
    local middle = a.step()
    assert(middle.reason == "better_field" and middle.region_left < 700 and middle.region_right > 703)
    assert(a.last.new_remaining == 2 and a.last.reason == "redistribute")
end
-- 同一处下跳，绳子在远端时回到当前落脚点要横穿整层；绳子就在脚边则值得转向。
do
    local redirect = require("lib.hunt.redistribute").redirect
    local a = run()
    local c = a.character
    c.x, c.y = 0, 0
    a.mobs(1, 4, 0)
    a.world.mobs[1].x, a.world.mobs[1].y = 375, 0
    for i = 2, 5 do
        a.world.mobs[i].y = 260
    end
    local goal = { spec = { request_id = "r" }, id = "g", runtime = { version = 5 } }
    local here = { platform = 1, x = 375, y = 0, left = 300, right = 500, eta = 3, ids = { [1] = true } }
    local below = {
        platform = 2,
        x = 0,
        y = 260,
        left = -100,
        right = 100,
        eta = 0.6,
        ids = { [11] = true, [12] = true, [13] = true, [14] = true },
    }
    local layout = dofile("bot/test/fixtures/synthetic.lua").navigation
    layout.platforms, layout.walls = {}, {}
    layout.terrain_left, layout.terrain_right = -1200, 1200
    for kind in pairs(layout.candidates) do
        layout.candidates[kind] = {}
    end
    for i, y in ipairs({ 0, 260 }) do
        layout.platforms[i] = {
            index = i,
            left = -1200,
            right = 1200,
            open_left = false,
            open_right = false,
            segments = { -1200, 1200, y, y },
        }
    end
    for _, x in ipairs({ 1000, 0, false }) do
        layout.ropes = x and { { index = 1, x = x, y1 = 0, y2 = 235, platforms = { 1, 0 } } } or {}
        goal.runtime.graph = assert(require("lib.movement.graph").build({ navigation = layout }, 1))
        local score = require("lib.hunt.fields").score
        here.count, below.count = 1, 4
        here.score, below.score = score(here, goal.runtime.graph, c, 1), score(below, goal.runtime.graph, c, 1)
        assert(below.score - here.score >= 4)
        a.last = nil
        assert(redirect(goal, a, a.world, here, below) == (x == 0))
        if x then
            assert(a.last.new_out_ms < a.last.out_ms and (a.last.gain_ms > 2000) == (x == 0))
        end
    end
end
local start = os.clock()
local u = run()
u.peer.x = 100
for _ = 1, 80 do
    assert(u.step().version == 1)
end
print(string.format("redistribute: 80 stable scans, %.2f ms/scan", (os.clock() - start) * 1000 / 80))
