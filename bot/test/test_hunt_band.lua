-- 用真实选场和处理器，替身只提供本端观察、时钟与执行体反馈。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local handler = require("lib.agent.hunt_handler")
local band = require("lib.hunt.band")
local fields = require("lib.hunt.fields")
local skills = require("lib.combat.skills")
local terrain = require("lib.terrain")

local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.terrain_right, nav.platforms, nav.ropes, nav.walls = 1980, {}, {}, {}
for k in pairs(nav.candidates) do nav.candidates[k] = {} end
for i, y in ipairs({100, 350, -600}) do
    nav.platforms[i] = {index = i, left = 0, right = 1980, open_left = true, open_right = true,
        segments = {0, 1980, y, y}}
end
local graph = assert(terrain.build(nav))
local c = {id = 7, x = 800, y = 100, hp = 100, max_hp = 100, on_ground = true, magic_origin_is_caster = true,
    job = 230, mp = 60, skills_complete = true, skills = {[2001005] = {level = 20, resource = {mpCon = 20, mad = 40}},
        [2301004] = {level = 20, resource = {mpCon = 24}}}}
local shot = assert(skills.choose(c))
local world = {character = c, mobs = {}, monsters_complete = true, map_id = 1, scene_generation = 8, ready = true}
c.party = {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
local function mob(id, x, y)
    y = y or 100
    return {object_id = id, template_id = 10, x = x, y = y,
        attack_rect = {left = x-15, right = x+15, top = y-40, bottom = y}}
end
local function assignment(seq, left, right)
    return {goal_id = "goal", request_id = "hunt", map_id = 1, scene_generation = 8, scope_seq = seq, revision = seq,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        phase = "active", deadline = 100, terrain_left = 0, x_min = left, x_max = right,
        x_max_inclusive = right == 1980, assist_px = 20}
end
local left, right = assignment(2, 0, 990), assignment(4, 990, 1980)
-- 两处原地可打、同分同耗时。只在没有硬区、风险或收益差时才可参考同场队友。
world.mobs = {mob(1, 550), mob(2, 1050)}
local peer = {x = 1050, y = 100}
local options = {best_only = true, target_scope = "primary", peer = peer}
assert(fields.scan(graph, world, shot, {best_only = true})[1].left == 350)
assert(fields.scan(graph, world, shot, options)[1].left == 850)
options.band = left
assert(fields.scan(graph, world, shot, options)[1].left == 350)
options.band = nil
world.mobs[3] = mob(3, 550)
assert(fields.scan(graph, world, shot, options)[1].left == 350)
local function scan(a, scope)
    return fields.scan(graph, world, shot, {band = a, target_scope = scope})[1]
end

-- 主区无缝，切点归右。两端各自读到 992、975 时，都可以从本区补打。
for _, x in ipairs({970, 975, 989, 990, 992, 1009, 1010}) do
    world.mobs = {mob(1, x)}
    for i, a in ipairs({left, right}) do
        c.x = i == 1 and 800 or 1180
        local primary, edge = scan(a, "primary"), scan(a, "edge")
        assert((primary ~= nil) == ((i == 1) == (x < 990)))
        assert((edge ~= nil) == (not primary and x < 1010))
        if primary or edge then assert(band.inside(a, (primary or edge).x)) end
    end
end
c.x, world.mobs = 1980, {mob(1, 1980)}
assert(scan(right, "primary").right == 1980)
c.x, world.mobs = 120, {mob(1, 970), mob(2, 990), mob(3, 993), mob(4, 1010)}
local home, edge = scan(left, "primary"), scan(left, "edge")
assert(home.count == 1 and home.right == 989 and edge.count == 2 and edge.left == 990 and edge.right == 1009)
assert(edge.eta > 0 and edge.x < 990 and #fields.members(graph, world, edge) == 2)
local fly = mob(2, 991, 64)
fly.can_fly = true
world.mobs = {fly}
assert(fields.refresh(graph, world, shot, edge, {band = left}).count == 1)
fly.x = 1010 -- 受击框仍跨线，按脚点撤下。
assert(not fields.refresh(graph, world, shot, edge, {band = left}) and not scan(left, "edge"))
local middle = assignment(6, 900, 1100)
c.x, world.mobs = 1000, {mob(1, 899), mob(2, 1101)}
assert(scan(middle, "edge").count == 1)
local spawns = {{x = 990, y = 350}, {x = 300, y = 350}, {x = 400, y = -600}}
assert(fields.scout(graph, world, spawns, {}, {band = left}).x == 300)
assert(not fields.scout(graph, world, spawns, {}, {band = left, blocked = {["1:2"] = true}}))
assert(band.inside(left, fields.entry(graph, world, {band = left}).x))

local goal = {id = "goal", tasks = {"move", "combat"}, spec = {request_id = "hunt", map_id = 1, character_id = 7,
    scene_generation = 8, hp_floor = 0.3, mob_ids = "10"}}
handler.start(goal)
local a, order
local env = {now = 0, real_now = 0, character = c, observe = function() return world end, event = function() end,
    scene = function() return {terrain = {status = "available", navigation = nav}} end,
    movement = function() return {max_speed = 125} end}
function env.read(topic)
    if topic == band.TOPIC then return a and {value = a} end
    local moving = topic == "agent.state.movement"
    return {value = {request_id = "hunt", goal_id = "goal", task_id = moving and "move" or "combat",
        hunt_version = order.version, can_redirect = true, phase = moving and "executing" or env.fight}}
end
function env.publish(_, value)
    assert(value.movement_id == "move" and value.combat_id == "combat")
    order = value
    return true
end
local function step(fight, elapsed)
    elapsed = elapsed or 0.51
    env.now, env.real_now, env.fight = env.now + elapsed, env.real_now + elapsed, fight or "area_empty"
    assert(not handler.update(goal, env))
    return order
end

-- 认领打断原来的暂停快照。等落地、缺蓝也不能提前确认入区；续租不重新选点。
assert(step().phase == "fight" and not order.scope_seq)
world.monsters_complete = false
assert(step().reason == "monsters_incomplete")
a = assignment(1, 0, 0)
a.phase = "hold"
assert(step().reason == "coord_hold" and order.scope_seq == 1)
a, world.monsters_complete, c.on_ground, c.x = left, true, false, 1480
assert(step().coord_entry and order.phase == "paused")
c.on_ground, c.mp = true, 0
assert(step().reason == "mp_insufficient" and order.coord_entry)
c.mp = 60
local entry = step()
assert(entry.phase == "scout" and entry.reason == "coord_entry" and entry.x < 990 and entry.coord_entry)
a.revision, a.deadline = 3, 110
assert(step().version == entry.version)
c.x, world.mobs = 840, {mob(1, 995)}
assert(step().target_scope == "primary" and not order.coord_entry and order.region_right == 989)
step()
assert(step().target_scope == "edge" and order.phase == "fight", order.phase .. ": " .. order.reason)
world.mobs[2] = mob(2, 100)
assert(step("engaged").target_scope == "primary" and order.phase == "travel" and order.x < 990)
local travel = order
c.x = 1010
assert(step().version == travel.version and not order.coord_entry, "有效路线可以临时借道")
c.x, world.mobs = 840, {mob(1, 995)}
step()
assert(step().target_scope == "edge")
world.mobs = {mob(1, 1010)}
assert(step("engaged", 0.05).phase == "wait", "越出补位带不继续追到下一轮扫描")
world.mobs = {mob(1, 995)}
assert(step().target_scope == "edge")
world.mobs = {mob(1, 989)}
assert(step("engaged", 0.05).target_scope == "primary")
c.x = 1010
assert(step().coord_entry and order.phase == "scout")
local version = order.version
a.revision, env.real_now = 4, env.real_now + 31
assert(step().reason == "band_unreachable" and order.version > version)
world.ready = false
assert(step().reason == "band_unreachable")
world.ready = true
c.x, c.mp = 840, 0
assert(step().reason == "band_unreachable")
env.real_now = a.deadline
assert(step().reason == "mp_insufficient" and not order.scope_seq and not order.coord_entry)
c.mp = 60
assert(step().reason == "nearby" and order.region_right > 990)

-- 暂停期间原始时钟仍在推进，恢复时不能再用过期的转场路线。
a, world.mobs = assignment(5, 0, 990), {mob(1, 100)}
a.deadline = env.real_now + 5
assert(step().scope_seq == 5)
step()
assert(step().phase == "travel")
world.monsters_complete = false
assert(step().reason == "monsters_incomplete" and order.scope_seq == 5)
env.real_now, world.monsters_complete = a.deadline, true
assert(step().reason == "nearby" and not order.scope_seq and order.region_right > 990)

-- 相同 X 的上下层只有指定层允许接战、选站位和探路。临时禁边也参与本端判定。
local function platforms(seq, text)
    local p = assignment(seq, 0, 0)
    p.deadline = env.real_now + 8
    p.x_min, p.x_max, p.x_max_inclusive, p.assist_px = nil, nil, nil, nil
    p.platforms, p.terrain_version = text, require("lib.hunt.geometry").version(nav)
    return p
end
a, c.x, c.y = platforms(7, "2:200:900"), 300, 100
world.mobs = {mob(1, 300, 100), mob(2, 450, 350), mob(3, 901, 350)}
local down = step()
assert(down.coord_entry and down.platform == 2 and down.y == 350 and down.x >= 200 and down.x <= 900)
local scope = goal.runtime.band
assert(not fields.reachable(graph, c, {band = scope, blocked = {["1:2"] = true}}))
assert(fields.scout(graph, world, spawns, {}, {band = scope}).x == 300)
assert(not fields.scout(graph, world, {{x=300,y=100}, {x=901,y=350}}, {}, {band = scope}))
assert(not scan(scope, "edge"))
local only = scan(scope, "primary")
assert(only.count == 1 and only.ids[2] and only.platform == 2 and only.y == 350)
c.y = 350
assert(step().phase == "fight" and not order.coord_entry and order.platform == 2)
local opportunity = require("lib.hunt.opportunity")
local previous_read, previous_mobs = opportunity.read, world.mobs
opportunity.read = function()
    return {{id=8,x=660,y=350,offers={{kind="attribute",skill_id=2301004,min_x=360,max_x=960,
        min_y=150,max_y=550,remaining_ms=1500,mp=24}}}}
end
world.mobs = {}
assert(step().reason == "support_position")
opportunity.read,world.mobs = previous_read,previous_mobs
c.y = 100
assert(step().coord_entry, "同层相遇途中被推离授权层必须重新入区，不借道")
a = platforms(8, "1:0:900,3:0:900")
assert(step().reason == "band_unreachable", "集合中部分不可达也不得认领")
a = platforms(9, "1:0:900")
a.terrain_version = "t1-00000000"
assert(step().reason == "band_unreachable")

-- 同层战斗中越界，落回最近入口仍可能一击出区。首次入区与换层不额外深入。
for _, sign in ipairs({1, -1}) do
    local edge = sign == 1 and 900 or 200
    local function x(distance) return edge - sign * distance end
    handler.start(goal)
    a, c.x, c.y = platforms(10, "1:200:900"), x(-80), 100
    world.mobs = {mob(1, x(180))}
    assert(step().x == x(16))
    c.x = x(20)
    assert(step().phase == "fight")
    step("engaged")
    c.x, c.on_ground = x(-10), false
    assert(step().reason == "movement_priority")
    c.x, c.on_ground = x(-60), true
    local recovery = step()
    assert(recovery.coord_entry and recovery.x == x(96) and recovery.selection_basis == "reentry_clearance",
        "回区按实际位移留空间并计入刹车余量")
    c.x = x(2)
    assert(step(nil, 0.05).version == recovery.version, "刚过线不立即放弃短距离回位")
    c.x = x(98)
    assert(step(nil, 0.05).phase == "fight" and not order.coord_entry)
    step("engaged")
    c.x = x(-20)
    world.mobs = {mob(2, x(45), 80)}
    assert(step().x == x(16), "不为回位穿过已观察到的怪物")
    c.x = x(10)
    assert(step().phase == "fight")
    c.x, world.mobs = x(-60), {mob(3, x(45), -400)}
    world.mobs[1].can_fly = true
    assert(step().selection_basis == "reentry_clearance", "高空飞行怪不阻塞地面")
    world.mobs[1].attack_rect = nil
    assert(step().x == x(16), "尚未入区时信息缺失即退回普通入口")
    c.x, world.mobs = x(5), {}
    assert(step().phase == "fight")
    c.x, c.on_ground = x(-60), false
    assert(step().phase == "paused")
    world.monsters_complete = false
    assert(step(nil, 0.05).reason == "monsters_incomplete")
    c.on_ground, world.monsters_complete = true, true
    assert(step(nil, 0.05).x == x(16), "不恢复缺样前的离区脚点")
    c.x = x(25)
    assert(step().phase == "fight")
    c.x = x(-60)
    assert(step().selection_basis == "reentry_clearance")
    c.x = x(1)
    assert(step(nil, 0.05).coord_entry)
    assert(step(nil, 1.01).phase == "fight", "卡在区内也不持续占用回位")
end

-- 同一场景反事实：只有本来就要换场、两边都要走且耗时相差不超过一拍时参考建议。
do
    local events = {}
    function env.event(topic, value)
        if topic ~= "hunt.advisory" then return end
        assert(require("lib.agent.protocol").flat(value) and #require("lib.io").encode(value) <= 1024)
        assert(not value.request_id and not value.goal_id and not value.character_id and not value.target_id)
        events[#events + 1] = value
    end
    local function choose(lease, mobs)
        handler.start(goal)
        a, c.x, c.y, world.mobs = lease, 800, 100, mobs
        if a then a.advisory, a.deadline = true, env.real_now + 8 end
        local n = #events
        assert(step().reason == "nearby" and not order.coord_entry)
        assert(step("engaged").version == 1 and #events == n)
        assert(step().version == 1 and #events == n)
        local next_order = step()
        assert(#events == n + (lease and 1 or 0))
        return next_order, events[n + 1]
    end
    local pair = {mob(1, 250), mob(2, 1380)}
    local natural = choose(nil, pair)
    assert(natural.phase == "travel" and natural.x < 800)
    local selected, event = choose(assignment(11, 990, 1980), pair)
    assert(selected.x > 990 and event.reason == "tie_break" and event.chosen == "advised" and event.available)
    assert(not event.matched and event.kind == "fixed" and selected.version == event.version)
    assert(event.local_count == 1 and event.advised_count == 1 and event.local_x == 250 and event.advised_x == 1380)
    assert(event.local_eta_ms < event.advised_eta_ms and event.advised_eta_ms - event.local_eta_ms <= 500)
    local movement = env.movement
    env.movement = function() return {max_speed = 120} end
    for _, x in ipairs({1339, 1340}) do
        local target, result = choose(assignment(11, 990, 1980), {mob(1, 321), mob(2, x)})
        assert((target.x > 990) == (x == 1339), "相差半秒仍同档，再远一个像素保留本地首选")
        assert((result.advised_eta_ms - result.local_eta_ms == 500) == (x == 1339))
    end
    env.movement = movement
    local aligned, hit = choose(platforms(12, "1:0:990"), pair)
    assert(aligned.x == natural.x and hit.matched and hit.reason == "aligned" and hit.chosen == "local")
    local remote, miss = choose(platforms(13, "3:0:1980"), pair)
    assert(remote.x == natural.x and not miss.available and miss.reason == "no_candidate")
    assert(miss.kind == "platform" and not miss.advised_count and not miss.advised_eta_ms)
    for _, mobs in ipairs({{mob(1, 250), mob(2, 1800)}, {mob(1, 250), mob(2, 1380), mob(3, 255)}}) do
        local better, rejected = choose(platforms(14, "1:990:1980"), mobs)
        assert(better.x < 800 and rejected.available and rejected.reason == "local_better")
    end
    local here, stay = choose(assignment(15, 990, 1980), {mob(1, 550), mob(2, 1050)})
    assert(here.phase == "fight" and stay.reason == "engage_here" and stay.chosen == "local")
    local wait, empty = choose(platforms(16, "1:0:990"), {})
    assert(wait.phase == "wait" and empty.reason == "no_field" and empty.chosen == "none")
    local n = #events
    for _ = 1, 5 do step() end
    assert(#events == n, "空图不按扫描频率重复记录")
end

-- 本区只有无法到达的高台时请求解除，不终止原 Hunt。
nav.platforms[1].right, nav.platforms[1].segments[2] = 980, 980
nav.platforms[2].right, nav.platforms[2].segments[2] = 980, 980
handler.start(goal)
a = right
a.deadline = env.real_now + 8
assert(step().reason == "band_unreachable")
c.party.generation = 7 -- 主控还没发布解除，但成员已改变。
assert(step().phase == "fight" and not order.scope_seq)
a.party_generation, a.scope_seq = 7, 6
assert(step().reason == "band_unreachable")
a.phase = "release"
assert(step().phase == "fight" and not order.scope_seq)
print("hunt band tests passed")
