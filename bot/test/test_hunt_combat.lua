-- 同一任务切换战场、探路与交战。使用真实选技、射程、站位和指令读取，只替换现场与输入边界。
local protocol = require("lib.agent.protocol")
local combat = require("lib.combat.executor")
local skills = require("lib.combat.skills")
local range = require("lib.hunt_range")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms = {
    {index = 1, left = -500, right = 980, segments = {-500, 980, 100, 100}},
    {index = 2, left = -500, right = 980, segments = {-500, 980, 60, 60}},
}
local function mob(id, x, y)
    y = y or 100
    return {object_id = id, x = x, y = y, hp_percent = 100, active = true,
        attack_rect = {left = x - 16, right = x + 16, top = y - 30, bottom = y}}
end

local function flyer(id, x, y)
    local m = mob(id, x, y)
    m.can_fly = true
    return m
end

local function setup(defense)
    local c = {x = 0, y = 100, hp = 100, max_hp = 100, mp = 30, job = 200, on_ground = true, action_idle = true,
        magic_origin_is_caster = true, skills_complete = true, skills = {
            ["2001004"] = {level = 1, resource = {mpCon = 6, mad = 20}},
        }}
    local w = {map_id = 1, scene_generation = 8, character = c, ready = true, monsters_complete = true, mobs = {}}
    local task = {executor = "combat", task_id = "c1", goal_id = "g1", request_id = "r1", map_id = 1,
        scene_generation = 8, hunt = true, directive_topic = "agent.combat.directive", hp_floor = 0.3, avoid_damage = defense}
    local state, facts = {}, {[protocol.task_topic("combat")] = {value = task}}
    local e = {now = 0, task = task, c = c, w = w, facts = facts, accepts = 0, casts = 0, face = "right", clear = true}
    e.observe = function() return w end
    e.navigation = function() return nav end
    e.facing = function() return e.face end
    e.aim, e.resolve = range.aim, skills.choose
    e.attack_terrain = function() return function() return e.clear end end
    e.read = function(topic) return facts[topic] end
    e.publish = function(topic, value)
        assert(protocol.flat(value)); facts[topic] = {value = value}
    end
    e.event = function(topic, value)
        if topic == "combat.accept" then e.accepts = e.accepts + 1 end
        if topic == "combat.attack" then e.attack = value end
        if topic == "combat.result" then e.result = value end
    end
    e.player = {skill = function(id)
        e.held = id
        if id then e.casts = e.casts + 1 end
        return true
    end}
    function e.order(version, phase)
        local order = {version = version, goal_id = "g1", request_id = "r1", map_id = 1, scene_generation = 8,
            combat_id = task.task_id, movement_id = "m1", phase = phase}
        if phase == "travel" or phase == "fight" then
            order.platform, order.mode = 1, "area_continuous"
            order.region_left, order.region_right, order.region_top, order.region_bottom = -200, 200, -20, 220
        end
        if phase == "travel" or phase == "scout" then order.x, order.y = 500, 100 end
        facts[task.directive_topic] = {value = order}
        return order
    end
    function e.move(version, phase)
        local move = {hunt_version = version, goal_id = "g1", request_id = "r1", map_id = 1, scene_generation = 8,
            task_id = "m1", phase = phase, x = 0, platform = 1, walk_to = 250}
        facts[protocol.state_topic("movement")] = {value = move}
        return move
    end
    function e.step(dt)
        e.now = e.now + (dt or 0.2)
        assert(combat.step(state, e))
        local report = facts[protocol.state_topic("combat")].value
        assert(report.task_id == task.task_id and report.request_id == "r1" and report.goal_id == "g1")
        assert(report.map_id == 1 and report.scene_generation == 8)
        return report
    end
    return e
end

-- 固定窗口与平台；只在附近首战允许原地打邻层。列表不全不出手、不报清空。
local e = setup()
e.order(1, "fight").local_area = true
e.w.mobs = {mob(1, 140, 60), mob(2, 190), mob(3, 210)}
local s = e.step()
assert(s.target_id == 2 and s.count == 1 and e.held == 2001004)
assert(e.attack.can_fly == nil and e.attack.target_x == nil and e.attack.target_y == nil)
e.w.mobs[2].hp_percent = 60
assert(e.step().hits == 1)
e.w.monsters_complete = false
assert(e.step().phase == "waiting_observation" and not e.held)
e.w.monsters_complete, e.w.mobs = true, {mob(1, 140, 60), mob(3, 210)}
assert(e.step().target_id == 1)
e.order(2, "fight")
s = e.step(0.01)
assert(s.hunt_version == 2 and s.tactic == "sweep" and s.target_id == 3 and e.held == 2001004)
e.w.mobs[2] = mob(3, 420)
assert(e.step().phase == "area_empty" and not e.held, "do not chase an out-of-window target")
assert(e.step(20).phase == "area_empty" and not e.result)
e.w.mobs = {mob(4, -150)}
s = e.step()
assert(s.phase == "need_facing" and s.reason == "left")
e.face = "left"
s = e.step()
assert(s.phase == "engaged" and s.attacks == e.casts and s.hits == 1)
e.facts[e.task.directive_topic] = nil
assert(e.step().phase == "waiting_directive" and not e.held)
e.order(1, "fight")
assert(e.step().reason == "directive_stale" and not e.held)
e.order(3, "wait")
assert(e.step().phase == "wait" and not e.held)
e.order(4, "paused")
assert(e.step().phase == "paused" and e.accepts == 1 and not e.result)

-- 邻层目标原地反复未命中后交还指挥，不为它请求跨层站位。
e = setup()
e.order(1, "fight").local_area = true
e.w.mobs = {mob(1, 140, 60)}
for _ = 1, 3 do assert(e.step(1.1).phase == "engaged") end
s = e.step(1.1)
assert(s.phase == "blocked" and s.reason == "dead_zone" and not s.x and not e.held)

-- 转场直至接战：只有同行走段、同任务、同版的前方威胁可攻击。改道撤下旧意图。
e = setup()
local order = e.order(1, "travel")
order.region_left, order.region_right = 400, 800
e.w.mobs = {mob(1, -140), mob(2, 120, 60), mob(3, 180), mob(4, 260), mob(5, 550)}
local move = e.move(1, "executing")
for key, invalid in pairs({task_id = "old", request_id = "old", goal_id = "old", scene_generation = 7,
    map_id = 2, hunt_version = 2, walk_to = 140, phase = "arrived", can_redirect = false}) do
    local saved = move[key]
    move[key] = invalid
    assert(not e.step().can_engage and not e.held)
    move[key] = saved
end
s = e.step()
assert(s.target_id == 3 and s.count == 1 and e.casts == 1)
assert(e.step().target_id == 3 and e.held == 2001004, "do not release after one intent on the same segment")
e.order(2, "scout")
assert(e.step().hunt_version == 2 and not e.held)
e.move(2, "executing")
assert(not e.step().can_engage and e.casts == 2)
e.c.x = 50
assert(e.step().target_id == 3 and e.casts == 3)
e.order(3, "travel")
e.w.mobs = {mob(6, -150)}
assert(e.step().can_engage and not e.held)
e.c.on_ground = false
assert(not e.step(0.01).can_engage)
e.c.on_ground, e.clear = true, false
assert(not e.step().can_engage)
e.clear = true
e.order(4, "fight")
e.c.on_ground = false
assert(e.step().phase == "waiting_position" and not e.held)
e.c.on_ground = true
assert(e.step().phase == "need_facing" and e.accepts == 1)

-- 在原战场之外寻找站位时，不管有没有设置类型，都能对当前行走段上的怪出手。
for _, defense in ipairs({true, false}) do
    e = setup(defense)
    local far = e.order(1, "fight")
    far.region_left, far.region_right = 450, 750
    e.w.mobs = {mob(21, 560), mob(22, 145), mob(23, -70)}
    local segment = e.move(1, "executing")
    segment.walk_to = 340
    s = e.step()
    if defense then
        assert(s.tactic == "clear_path" and s.target_id == 22 and e.held == 2001004)
    else
        assert(not e.held and s.target_id == 21)
    end
    segment.can_redirect = false
    assert(e.step().reason == "movement_priority" and not e.held)
end

-- 身后目标稍近，但当前朝向已有可打目标时不反复转向。
e = setup()
e.order(1,"fight")
e.w.mobs = {mob(1,-90),mob(2,145)}
assert(e.step().target_id == 2 and e.held == 2001004)
e.w.mobs[2] = nil
assert(e.step().reason == "left" and not e.held)

-- 同一只贴身怪持续超过停滞期限仍攻击；另一侧有怪、跳跃、缺箭和取消分别处理。
local techniques = require("lib.combat.tactics")
local session = {}
local saved_bow, saved_claw = package.loaded["lib.combat.bow"], package.loaded["lib.combat.jump_throw"]
package.loaded["lib.combat.bow"], package.loaded["lib.combat.jump_throw"] = nil, nil
assert(not techniques(session, 200) and not techniques(session, 420))
assert(not package.loaded["lib.combat.bow"] and not package.loaded["lib.combat.jump_throw"])
assert(techniques(session, 300).contact and not package.loaded["lib.combat.jump_throw"])
local archery = techniques(session, 312)
for _, job in ipairs({320, 321, 322}) do
    assert(techniques(session, job) == archery and not package.loaded["lib.combat.jump_throw"])
end
package.loaded["lib.combat.bow"] = nil
assert(techniques(session, 400).can_start and not package.loaded["lib.combat.bow"])
assert(not techniques(session, 100))
package.loaded["lib.combat.bow"], package.loaded["lib.combat.jump_throw"] = saved_bow, saved_claw
local function bow(job)
    local t = setup(true)
    local crossbow = job and job >= 320
    local weapon = crossbow and 1462003 or 1452051
    t.c.job, t.c.on_rope = job or 300, false
    t.c.attack_profile = {family = crossbow and "crossBow" or "bow", weapon_id = weapon,
        action_set = crossbow and 4 or 3, move_action = 8}
    t.c.skills = {[3000002] = {level=8}, [3001005] = {level=4,resource={mpCon=10,damage=98,bulletCount=2}}}
    t.w.inventory_info = {status="ok",checksums_valid=true,equipped={{slot=-11,item_id=weapon}},
        items={{item_id=crossbow and 2061000 or 2060000,quantity=400}}}
    t.w.mobs = {mob(10,25),mob(11,180)}
    t.order(1,"fight")
    return t
end
for _, job in ipairs({300, 320, 321, 322}) do
    e = bow(job)
    for i=1,20 do
        e.c.action_idle = i%2 == 0
        s = e.step(1.1)
        assert(s.tactic == "bow_contact" and s.hold_position and s.target_id == 10 and not s.x)
        assert(e.held == 3001005 and s.phase == "engaged" and not s.jump_id and s.dead_zone_samples == 0)
    end
    e.w.mobs[1] = mob(10,112)
    e.w.mobs[2] = mob(11,102)
    s = e.step()
    assert(s.target_id == 10 and s.tactic == "single" and e.held == 3001005 and not s.hold_position)
    e.w.mobs = {mob(10,20),mob(12,-25)}
    assert(e.step().tactic ~= "bow_contact" and not e.held)
end
e = bow(320)
e.w.inventory_info.items = {{item_id=2060000,quantity=2000},{item_id=2061000,quantity=1}}
assert(e.step().reason == "projectile_ammo_unverified" and not e.held)
e.w.inventory_info.items[2].quantity = 2
assert(e.step().tactic == "bow_contact" and e.held == 3001005)
e.c.attack_profile.family = "bow"
assert(e.step().phase == "paused" and not e.held)
e = bow(320)
e.task.skill_id = 3001004
e.c.skills[3001004] = {level=1, resource={mpCon=7,damage=190}}
e.w.inventory_info.items[1].quantity = 1
assert(e.step().tactic == "bow_contact" and e.held == 3001004)
e.w.mobs[1] = mob(10,120)
assert(e.step().tactic == "single" and e.held == 3001004)
e = bow()
e.w.mobs[1] = mob(10,-25)
assert(e.step().reason == "left" and not e.held)
e.face = "left"
assert(e.step().tactic == "bow_contact" and e.held == 3001005)
e.c.on_ground = false
assert(e.step().reason == "movement_priority" and not e.held)
e.c.on_ground, e.w.inventory_info.items = true, {}
assert(e.step().phase == "paused" and not e.held)
e = bow()
e.task.mob_ids = "100101"
e.w.mobs[1].template_id, e.w.mobs[2].template_id = 100100, 100101
for i=1,20 do assert(e.step(1.1).tactic == "clear_path" and e.held == 3001005) end
e.w.mobs[2] = nil
assert(e.step().phase == "area_empty" and not e.held)
e = bow()
e.order(2,"travel")
e.move(2,"executing")
for i=1,4 do assert(e.step().tactic == "bow_contact" and e.held == 3001005) end
e.facts[protocol.control_topic("combat")] = {value={task_id=e.task.task_id,action="cancel"}}
e.step()
assert(not e.held and e.result.status == "cancelled")

-- 即使关闭沿途防御仍能提前通知可接战。进入交战后边走边给攻击意图，由原版协调。
local function thief(defense)
    local t = setup(defense)
    t.c.job, t.c.attack_profile = 400, {family = "swordOL", weapon_id = 1472061, action_set = 7, move_action = 2}
    t.c.skills = {["4001344"] = {level = 10, resource = {mpCon = 11, damage = 100, bulletCount = 2}}}
    t.w.inventory_info = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1472061}},
        items = {{item_id = 2070015, quantity = 4}}}
    t.w.mobs = {mob(7, 160)}
    return t
end
e = setup(false)
e.order(1, "travel")
e.move(1, "executing")
e.w.mobs = {mob(7, 160)}
assert(e.step().can_engage and e.casts == 0)
e = thief(false)
e.order(1, "travel")
e.move(1, "executing")
assert(e.step().can_engage and not e.held)
e.order(2, "fight")
assert(e.step().phase == "engaged" and e.held == 4001344)
e.c.attack_profile.move_action, e.c.action_idle = 8, false
for _ = 1, 10 do
    s = e.step(0.03)
    assert(s.phase == "engaged" and e.held == 4001344 and s.attacks == 1)
end
e.c.action_idle = true
assert(e.step(0.5).phase == "engaged" and e.held == 4001344)
e.w.mobs[1].hp_percent = 45
assert(e.step(0.05).hits == 1 and e.held == 4001344)
e.w.mobs = {mob(8, 150)}
assert(e.step(0.03).target_id == 8 and e.held == 4001344)
e.w.mobs[1] = mob(8, 20)
assert(e.step(0.03).phase == "positioning" and not e.held, "late HP must not delay repositioning")
e.w.inventory_info.items = {}
assert(e.step().phase == "paused" and not e.held and not e.result)
-- 两只怪交错时瞄准更近的一只，上一发的延迟掉血仍只计一次。
e = thief(true)
e.order(1, "fight")
e.w.mobs = {mob(7, 163), mob(8, 165)}
e.w.mobs[1].hp_percent = 85
assert(e.step().target_id == 7 and e.held == 4001344)
e.c.action_idle = false
e.w.mobs[1] = mob(7, 166)
e.w.mobs[1].hp_percent = 85
assert(e.step(0.06).target_id == 8 and e.held == 4001344)
e.w.mobs[1].hp_percent = 50
assert(e.step(0.17).hits == 1 and e.held == 4001344)
assert(e.step(0.2).hits == 1)
local scout = thief(true)
scout.order(1, "scout")
move = scout.move(1, "executing")
s = scout.step()
assert(s.phase == "engaged" and scout.held == 4001344 and s.hunt_version == 1)
scout.order(2, "travel")
s = scout.step(0.01)
assert(s.hunt_version == 2 and not scout.held)
scout.w.map_id = 2
scout.step()
assert(scout.result.reason == "map_changed" and not scout.held)

-- 站位请求不跨版；同版受阻持续反馈直到指挥跳过该对象，新版恢复原任务。
e = setup()
order = e.order(1, "fight")
order.region_right = 600
e.w.mobs = {mob(8, 510)}
s = e.step()
assert(s.phase == "positioning" and s.x and s.y and s.target_id == 8)
move = e.move(1, "executing")
move.can_redirect = false
e.w.mobs = {mob(8, 120)}
local held = e.step()
assert(held.phase == "positioning" and held.x == s.x and held.y == s.y and not e.held)
move = e.move(1, "blocked")
move.target_id, move.reason = 8, "no_progress"
s = e.step()
assert(s.phase == "blocked" and s.target_id == 8 and not s.x)
e.facts[protocol.state_topic("movement")] = nil
e.w.mobs = {mob(8, 110), mob(9, 160)}
assert(e.step(18).phase == "blocked" and e.casts == 0)
e.order(2, "fight").skip_ids = "7,8"
s = e.step()
assert(s.target_id == 9 and s.count == 1 and e.casts == 1)
e.c.mp = 1
assert(e.step().reason == "mp_insufficient" and not e.held)
e.c.mp = 30
assert(e.step(20).phase == "engaged")
e.order(3, "fight")
e.w.mobs = {mob(10, 110)}
e.w.mobs[1].attack_rect = nil
s = e.step()
assert(s.phase == "blocked" and s.target_id == 10 and not e.result)
e.order(4, "fight")
e.w.mobs = {mob(11, 175)}
assert(e.step().phase == "engaged")
assert(e.step(16).reason == "attack_stalled" and not e.result)
e.order(5, "fight")
assert(e.step().phase == "engaged" and e.accepts == 1)
e.facts[protocol.control_topic("combat")] = {value = {task_id = "c1", action = "cancel"}}
e.step()
assert(not e.held and e.result.status == "cancelled")
e.task.task_id = "c2"
e.order(1, "fight")
assert(e.step().hunt_version == 1 and e.accepts == 2 and e.held)
e.c.hp = 30
e.step()
assert(not e.held and e.result.reason == "hp_floor")

-- 怪物脚点距两层各 20 像素。只有明确能飞且受击框、弹道、朝向都通过时才出手。
e = setup()
e.order(1, "fight").local_area = true
e.w.mobs = {mob(20, -140, 80)}
assert(e.step().phase == "area_empty")
e.w.mobs[1].can_fly = false
assert(e.step().phase == "area_empty")
e.w.mobs[1] = flyer(20, -140, 80)
e.w.mobs[1].attack_rect = nil
assert(e.step().phase == "area_empty")
e.w.mobs[1] = flyer(20, -140, 80)
e.clear = false
assert(e.step().reason == "terrain_blocked" and e.attack == nil)
assert(e.step().phase == "blocked" and not e.held)
e.order(2, "fight")
e.clear = nil
assert(e.step().phase == "waiting_observation")
assert(e.casts == 0)
assert(e.step(16).reason == "attack_stalled" and not e.held)
e.order(3, "fight")
e.clear = true
assert(e.step().phase == "need_facing" and not e.held)
e.face, e.c.action_idle = "left", false
assert(e.step().phase == "engaged" and e.held == 2001004)
e.c.action_idle = true
assert(e.step().phase == "engaged" and e.held == 2001004)
assert(e.attack.can_fly and e.attack.target_id == 20 and e.attack.target_x == -140 and e.attack.target_y == 80)
e.order(4, "fight").skip_ids = "20"
assert(e.step().phase == "area_empty" and not e.held)

-- 过高或暂时需要拉开距离的飞行怪不挤掉能打的地面怪。飞走时撤销旧站位，不跟出区。
e = setup()
e.order(1, "fight")
e.w.mobs = {flyer(21, 40, -15), flyer(22, 80, 30), mob(23, 175)}
s = e.step()
assert(s.target_id == 23 and s.phase == "engaged" and s.count == 1)
e.order(2, "fight")
e.w.mobs = {flyer(22, 80, 30)}
s = e.step()
assert(s.phase == "positioning" and s.x < 0 and s.x >= -200 and s.y == 100 and not e.held)
e.w.mobs = {flyer(22, 205, 30)}
s = e.step()
assert(s.phase == "area_empty" and not s.x and not s.y)
e.w.mobs = {flyer(22, 80, 30)}
e.order(3, "fight").platform = 2
assert(e.step().phase == "area_empty" and not e.held, "never switch floors to chase a flyer")
e.w.mobs = {flyer(22, 140, 80)}
assert(e.step().phase == "engaged", "a shot from here does not require reaching the planned floor")
order = e.order(4, "fight")
order.region_left, order.region_right = 400, 800
e.w.mobs = {flyer(22, 650, 80)}
assert(e.step().phase == "area_empty", "a move longer than half the window requires a new field")

-- 途中可提前交接，但关闭防御时不能抢打。开启防御时沿地面路段正向攻击，不抢关键移动。
e = setup(false)
e.order(1, "travel").platform = 2
e.move(1, "executing")
e.w.mobs = {flyer(24, 140, 80)}
assert(e.step().can_engage and e.casts == 0)
e.clear = false
assert(not e.step().can_engage and e.casts == 0)
e = setup(true)
e.order(1, "scout")
move = e.move(1, "executing")
e.w.mobs = {flyer(24, 140, 80)}
move.can_redirect = false
assert(e.step().reason == "movement_priority" and not e.held)
move.can_redirect = true
assert(e.step().target_id == 24 and e.casts == 1)

-- 狩猎窗口限制主动目标，不为同一发可能误中窗外的怪放弃攻击。
e = thief(false)
e.c.attack_profile.move_action = 4
e.order(1, "fight")
e.w.mobs = {flyer(25, 150, 80), flyer(26, 180, 80), flyer(27, 210, 80)}
s = e.step()
assert(s.target_id == 25 and s.count == 2 and e.held == 4001344)
e.w.mobs[2] = e.w.mobs[3]
e.w.mobs[3] = nil
for _ = 1, 5 do
    assert(e.step(1.1).phase == "engaged" and e.held == 4001344, "incidental hits are not a dead zone")
end

-- 密集飞行怪只申请最近一个可用短移点。弹道受阻时不改在另一个几何点反复试射。
e = thief(false)
e.c.attack_profile.move_action = 4
e.order(1, "fight")
e.w.mobs = {}
for i = 1, 20 do e.w.mobs[i] = flyer(i, 35+i, 85) end
s = e.step()
assert(s.phase == "positioning" and s.count == 1 and s.target_id == 1 and s.x < 0 and not e.held)
for i = 1, 20 do e.w.mobs[i] = flyer(i, 140+i, 80) end
e.clear = false
s = e.step()
assert(s.phase == "blocked" and s.reason == "terrain_blocked" and not s.x and not e.held)

-- 预选不应提前用完本拍的射线预算，即使同向目标多于 12 个也能核验第一发。
for _, group in ipairs({setup(), thief(false)}) do
    if group.c.attack_profile then group.c.attack_profile.move_action = 4 end
    group.order(1, "fight")
    for i = 1, 20 do group.w.mobs[i] = flyer(i, 140+i, 80) end
    local queries = 0
    group.attack_terrain = function()
        return function()
            queries = queries + 1
            if queries <= 12 then return true end
        end
    end
    assert(group.step().phase == "engaged" and queries == 1 and group.casts == 1)
end
-- 同一场狩猎里按实际可达的对象数换技能；区域人数、两段伤害都不算群攻。
local function fire()
    local a = setup()
    a.c.job, a.c.mp = 212, 200
    a.c.skills["2001005"] = {level=20, resource={mpCon=20, mad=40, attackCount=2}}
    a.c.skills["2111002"] = {level=5, resource={mpCon=24, mad=70, mobCount=6}}
    a.task.skill_id, a.task.area_skill_id = 2001005, 2111002
    a.order(1, "fight")
    return a
end
e = fire()
e.w.mobs = {mob(1, 80), mob(2, 180)}
assert(e.step().tactic == "single" and e.held == 2001005)
e.w.mobs[2] = mob(2, -100)
assert(e.step(1.2).tactic == "area" and e.held == 2111002 and e.attack.tactic == "area")
e.w.mobs[2] = nil
assert(e.step(1.2).tactic == "single" and e.held == 2001005 and e.accepts == 1)
e.w.mobs[2] = mob(2, 110)
e.c.mp = 20
assert(e.step(1.2).tactic == "single" and e.held == 2001005)
e = fire()
e.task.skill_id = nil
e.w.mobs = {mob(1, 10)}
assert(e.step().tactic == "area" and e.held == 2111002)
e = fire()
e.task.area_skill_id = nil
e.w.mobs = {mob(1, 75), mob(2, 95)}
assert(e.step().tactic == "single" and e.held == 2001005)

-- 单体不主动钻过近处的怪堆去追远怪；法术可打近身目标，不硬套投射下限。
e = fire()
e.task.area_skill_id = nil
e.w.mobs = {mob(1, 16)}
e.w.mobs[1].attack_rect.right = 59
assert(e.step().phase == "engaged" and e.held == 2001005)
local space = require("lib.combat.space")
local clear = space.room({mobs={mob(2, 70),mob(3, 85)}}, nav.platforms[1],
    assert(skills.choose(e.c, nil, 2001005)), mob(4,350), 0)
assert(not clear(78,100,12) and not clear(150,100,12) and clear(30,100,12))

-- 目标站在没有余地的独立小台上。角色从自己的平台靠近，不要求走到目标脚点。
local saved = nav.platforms
nav.platforms = {{index=1,left=485,right=535,segments={485,535,100,100}},
    {index=2,left=-150,right=430,segments={-150,430,100,100}}}
e = fire()
e.task.area_skill_id = nil
e.order(1,"fight").region_right = 550
e.w.mobs = {mob(5,510)}
local next_point = e.step()
assert(next_point.tactic == "cross_platform" and next_point.x < 430 and next_point.x > 100)
e.c.x, e.c.y = next_point.x, next_point.y
assert(e.step().phase == "engaged" and e.attack.tactic == "cross_platform")
nav.platforms = {saved[1]}
-- 跳跃只由同版移动授权，初升一发。下一拍即使仍在上升也不再提交。
local function close_star(dx)
    local a = thief(true)
    a.c.attack_profile.move_action, a.c.on_rope = 4, false
    a.c.movement, a.c.physics = {max_jump_height=77}, {velocity={x=0,y=0}}
    a.w.mobs = {mob(7,dx)}
    a.w.mobs[1].attack_rect.top = 48
    a.order(1,"fight")
    a.move(1,"holding")
    return a
end
e = close_star(69)
e.c.attack_profile.move_action = 8
local takeoff = e.step()
assert(takeoff.phase == "jump_throw" and takeoff.jump_id and takeoff.jump_hp == 100 and not e.held)
move = e.move(1,"jump_throw")
move.jump_id, move.target_id, move.can_redirect = takeoff.jump_id, 7, false
e.c.on_ground, e.c.physics.velocity.y, e.c.y = false,-350,87
assert(e.step(.03).phase == "jump_throw" and not e.held)
e.c.y = 77
assert(e.step(.03).phase == "jump_throw" and not e.held, "tall target still in melee range")
e.c.y = 62
assert(e.step(.03).tactic == "jump_throw" and e.held == 4001344 and e.attack.tactic == "jump_throw")
assert(e.step(.03).phase == "engaged" and not e.held and e.casts == 1)
e = close_star(14)
assert(e.step().phase == "positioning" and not e.held)
e = close_star(68)
assert(e.step().jump_id)
e.c.on_ground, e.c.physics.velocity.y, e.c.y = false,-350,78
assert(e.step(.06).reason == "jump_interrupted" and not e.held)
nav.platforms = saved
-- 偏好只决定主动追击，挡路、同一发群攻、沿途防御均可包含其他类型。
local function typed(id, x, template, y)
    local target = mob(id, x, y)
    target.template_id = template
    return target
end
e = fire()
e.task.mob_ids = "100101"
e.w.mobs = {typed(1,45,100100), typed(2,110,100101)}
s = e.step()
assert(s.tactic == "area" and s.count == 1 and s.target_id == 2 and e.held == 2111002)
e.w.mobs = {typed(1,45,100100), typed(3,75,130101)}
assert(e.step(1.2).phase == "area_empty" and not e.held and e.casts == 1)
e.w.mobs = {typed(1,45,100100), typed(3,75,130101), typed(4,180,100101)}
assert(e.step(1.2).tactic == "single" and e.held == 2001005 and e.attack.target_id == 4)

e = setup()
e.task.mob_ids = "100101"
e.order(1,"fight").region_right = 650
e.w.mobs = {typed(1,-90,130101), typed(2,135,100100), typed(3,550,100101), typed(4,70,130101,60)}
s = e.step()
assert(s.count == 1 and s.tactic == "clear_path" and e.attack.target_id == 2 and not s.x)
e.w.mobs[2] = typed(2,-120,100100)
s = e.step(1.2)
assert(s.phase == "positioning" and s.target_id == 3 and not e.held and e.casts == 1)
e.w.mobs[3] = typed(3,550,130101)
assert(e.step().phase == "area_empty" and not e.held)

for _, defense in ipairs({true, false}) do
    e = setup(defense)
    e.task.mob_ids = "100101"
    e.order(1,"travel")
    e.move(1,"executing")
    e.w.mobs = {typed(1,-80,130101), typed(2,165,100100), typed(3,260,100101)}
    s = e.step()
    assert(not s.can_engage and s.count == 0)
    assert(defense and e.attack.target_id == 2 or not defense and not e.attack)
end
e = thief(false)
e.c.attack_profile.move_action = 4
e.task.mob_ids = "100101"
e.order(1,"fight")
e.w.mobs = {typed(2,130,100100), typed(3,190,100101)}
assert(e.step().target_id == 3 and e.held == 4001344, "intervening mob may receive the shot")
e.w.mobs[1] = typed(2,35,100100)
assert(e.step(1.2).phase ~= "engaged" and not e.held, "keep close swing guard for all mobs")

-- 预选、提前交接和实际出手使用相同的投射替选边界。
e = thief(false)
e.c.attack_profile.move_action = 4
e.c.skills[4000001] = {level=8}
e.task.mob_ids = "100101"
e.order(1,"travel").region_right = 400
e.move(1,"executing")
e.w.mobs = {typed(2,130,100100), typed(3,240,100101)}
assert(e.step().can_engage and not e.held)
e.order(2,"fight").region_right = 400
assert(e.step().target_id == 3 and e.held == 4001344)

-- 高台主攻在右上方，但需要向左退才能打到。不要为了右边杂怪停步或折返。
nav.platforms = {saved[1], {index=2,left=100,right=380,segments={100,380,20,20}}}
e = fire()
e.task.area_skill_id, e.task.mob_ids = nil, "100101"
e.order(1,"fight").platform = 2
e.w.mobs = {typed(11,120,100101,20), typed(22,70,100100)}
s = e.step()
assert(s.phase == "positioning" and s.target_id == 11 and s.x < 0 and not e.held)
nav.platforms = saved

-- 当前朝向能打两只主攻，另一边虽有一只主攻和更多杂怪，不能牺牲主攻覆盖数。
local melee = {job=100, mp=100, hp=100, max_hp=100, attack_profile={weapon_id=1322005, family="mace", action_set=1},
    skills={[1001005]={level=1,resource={damage=72,hpCon=8,mpCon=6,mobCount=6}}}}
local swing = assert(skills.loadout(melee,{status="ok",checksums_valid=true,equipped={{slot=-11,item_id=1322005}}},
    {area_skill_id=1001005})).area
local primary = {typed(1,46,100101),typed(2,62,100101),typed(3,-49,100101)}
local extra = {typed(4,-58,100100),typed(5,-60,100100),typed(6,-67,100100)}
local focus, total, direction = space.coverage(swing,primary,e.c,"left",extra)
assert(direction == "right" and total == 2 and focus.object_id == 1)
print("hunt combat directive and coordination tests passed")
