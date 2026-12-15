-- 从共享事实到输入槽，保留真实指令校验、选技、弹道和站位。故意给出跨切点的窗口，
-- 验证即便目标在选场后移动，执行体也不用旧坐标或受击框判归属。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local protocol = require("lib.agent.protocol")
local combat = require("lib.combat.executor")
local band = require("lib.hunt.band")
local range = require("lib.hunt_range")
local encode = require("lib.io").encode
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms = {{index = 1, left = -500, right = 980, segments = {-500, 980, 100, 100}}}

local function mob(id, x, template, y)
    y = y or 100
    return {object_id = id, template_id = template or 100101, x = x, y = y, hp_percent = 100,
        attack_rect = {left = x - 16, right = x + 16, top = y - 30, bottom = y}}
end

local function setup(cut, scope, phase)
    phase = phase or "fight"
    local c = {x = 0, y = 100, hp = 100, max_hp = 100, mp = 100, job = 200, on_ground = true,
        action_idle = true, magic_origin_is_caster = true, skills_complete = true,
        skills = {[2001004] = {level = 1, resource = {mpCon = 6, mad = 20}}}}
    local w = {map_id = 1, scene_generation = 8, character = c, ready = true, monsters_complete = true, mobs = {}}
    c.id, c.party = 7, {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
    local task = {executor = "combat", task_id = "c1", goal_id = "g1", request_id = "r1", map_id = 1,
        scene_generation = 8, hunt = true, directive_topic = "agent.combat.directive", hp_floor = 0.3}
    local a = {goal_id = "g1", request_id = "r1", map_id = 1, scene_generation = 8, revision = 4, scope_seq = 3,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        generation = 2, phase = "active", deadline = 40, terrain_left = -500, x_min = -500,
        x_max = cut, x_max_inclusive = false, assist_px = 20}
    local order = {goal_id = "g1", request_id = "r1", combat_id = "c1", movement_id = "m1", map_id = 1,
        scene_generation = 8, version = 1, scope_seq = 3, phase = phase, platform = 1, mode = "area_continuous",
        region_left = -200, region_right = 650, region_top = -20, region_bottom = 220, target_scope = scope,
        x = cut - 1, y = 100}
    local move = {goal_id = "g1", request_id = "r1", task_id = "m1", map_id = 1, scene_generation = 8,
        scope_seq = 3, applied_version = 1, hunt_version = 1, phase = phase == "fight" and "holding" or "executing",
        x = 0, platform = 1, walk_to = 260}
    local facts = {[protocol.task_topic("combat")] = task, [task.directive_topic] = order,
        [protocol.state_topic("movement")] = move, [band.TOPIC] = a}
    local e = {now = 0, real_now = 1, c = c, w = w, task = task, order = order, move = move, a = a,
        character = c, facts = facts, casts = 0, events = 0, aim = range.aim}
    e.observe = function() return w end
    e.facing = function() return "right" end
    e.navigation = function() return nav end
    e.attack_terrain = function() return function() return true end end
    e.read = function(topic) return {value = facts[topic]} end
    e.publish = function(topic, value)
        assert(protocol.flat(value) and #encode(value) <= 1024)
        facts[topic] = value
        return true
    end
    e.event = function(topic, value)
        assert(protocol.flat(value) and #encode(value) <= 1024)
        if topic == "combat.attack" then e.attack = value end
        if topic == "combat.audit" then e.audit, e.events = value, e.events + 1 end
        return true
    end
    e.player = {skill = function(id)
        e.held = id
        if id then e.casts = e.casts + 1 end
        return true
    end}
    local state = {}
    function e.step(dt)
        e.now, e.real_now = e.now + (dt or 0.2), e.real_now + (dt or 0.2)
        assert(combat.step(state, e))
        return facts[protocol.state_topic("combat")]
    end
    return e
end

-- 主区先选；焦点、飞行和近身受击框不能把邻区算入主攻。续租不改指令版本。
local e = setup(100, "primary")
e.order.focus_object_id = 1
e.w.mobs = {mob(1, 100), mob(2, 90)}
e.w.mobs[1].can_fly = true
local s = e.step()
assert(s.scope_seq == 3 and s.coord_revision == 4 and s.target_id == 2 and s.count == 1)
assert(e.attack.target_scope == "primary" and e.attack.x == 0 and e.attack.target_x == 90)
assert(e.attack.generation == 2 and e.attack.x_max == 100 and not e.attack.x_max_inclusive)
assert(e.audit.primary_sent == 1 and e.audit.primary_blocked > 0 and e.audit.primary_violations == 0)
e.a.revision = 5
e.w.mobs[2].hp_percent = 90
s = e.step()
assert(s.hunt_version == 1 and s.coord_revision == 5 and e.events == 1 and e.casts == 2)
e.a.phase, e.a.scope_seq, e.a.revision = "hold", 4, 6
e.order.phase, e.order.reason, e.order.scope_seq, e.order.version = "paused", "coord_hold", 4, 2
s = e.step(.01)
assert(s.phase == "paused" and s.target_id == 0 and not e.held and not s.x and s.scope_seq == 4)
assert(e.events == 2 and e.audit.primary_sent == 2 and e.audit.scope_seq == 3)

-- 共享指令未变，退队仍当拍放键，不把旧分区的目标当成独立狩猎目标。
e = setup(100, "primary")
e.w.mobs = {mob(1, 90)}
assert(e.step().phase == "engaged" and e.held)
e.c.party = nil
assert(e.step(.01).phase == "waiting_directive" and not e.held and e.casts == 1)

-- 同一个窗口持续刷新，旧目标离场与新目标出现之间可能没有空拍。
-- 即使没有扣蓝或可比较的 HP，连续换怪也不能误报同一目标停滞。
e = setup(100, "primary")
for i = 1, 18 do
    e.w.mobs = {mob(i, 90)}
    local step = e.step(1)
    assert(step.phase == "engaged" and step.target_id == i, step.reason)
end
assert(e.casts == 18)

-- 补位带左闭右开。越界、借道、租约过期后都不续攻；不把旧指令当作自由狩猎。
e = setup(100, "edge")
e.w.mobs = {mob(1, 100), mob(2, 120)}
assert(e.step().target_id == 1 and e.attack.target_scope == "edge" and e.audit.edge_sent == 1)
e.w.mobs[1] = mob(1, 120)
assert(e.step().phase == "area_empty" and not e.held)
e.w.mobs[1], e.c.x = mob(1, 119), 100
assert(e.step().reason == "outside_band" and not e.held)
e.c.x = 0
assert(e.step().phase == "engaged" and e.casts == 2)
e.real_now = 41
s = e.step(.01)
assert(s.phase == "waiting_directive" and not s.scope_seq and not e.held and e.audit.edge_sent == 2)

-- 104000100 实录：右侧没有主攻目标，蓝蜗牛在 339 ms 内穿过左侧补位带再退出。
-- 只复用观察轨迹；将切点 990 平移到 0，替身预先站在主区内，不能据此断言实机命中。
do
    local right = setup(500, "edge")
    right.a.x_min, right.c.x, right.order.x = 0, 60, 60
    right.a.participants, right.c.party.member_ids = "6,7", {6, 7}
    right.order.region_left, right.order.region_right = -20, -1
    right.facing = function() return "left" end
    local elapsed = 0
    local track = {
        {0, 969}, {78, 975}, {127, 977}, {199, 981}, {231, 981},
        {289, 981}, {322, 980}, {383, 977}, {417, 974}, {503, 967},
    }
    for _, point in ipairs(track) do
        local at, x = point[1], point[2]
        right.w.mobs = {mob(1, x - 990), mob(2, 945 - 990)}
        local result = right.step((at - elapsed) / 1000)
        elapsed = at
        if x >= 970 then
            assert(result.target_id == 1 and right.held and right.attack.target_scope == "edge")
        else
            assert(not right.held and result.target_id == 0)
        end
    end
    assert(right.audit.edge_sent > 0 and right.audit.edge_violations == 0)
end

-- 目标窗口裁成 20px 后，飞行短移仍可在主区拉开；不能跨线找原本更近的站位。
e = setup(80, "edge")
e.order.region_left, e.order.region_right = 80, 100
e.w.mobs = {mob(1, 80, nil, 30)}
e.w.mobs[1].can_fly = true
s = e.step()
assert(s.phase == "positioning" and s.x < -10 and s.x >= -200 and e.audit.stance_sent == 1)
e.w.mobs[1].x = 100
s = e.step(.01)
assert(not s.x and s.target_id == 0 and not e.held)
e = setup(80, "edge")
e.a.x_min = 0
e.w.mobs = {mob(1, 80, nil, 30)}
e.w.mobs[1].can_fly = true
s = e.step()
assert(not s.x and e.audit.stance_blocked > 0 and e.audit.stance_sent == 0)

-- 只在主区清障；补位主攻远在另一侧时仍不得为它选区外站位。
e = setup(540, "edge")
e.task.mob_ids = "100101"
e.w.mobs = {mob(1, 550), mob(2, 135, 100100)}
assert(e.step().tactic == "clear_path" and e.attack.target_id == 2 and e.attack.target_scope == "primary")
assert(e.audit.clear_sent == 1 and e.audit.edge_sent == 0)
e.w.mobs[2] = nil
s = e.step(1.2)
assert(s.phase == "positioning" and s.x < 540 and not e.held)

-- 沿途防御只看主区，提前接战只看本次目标；入区、移动旧版和关闭防御均不出手。
e = setup(100, "edge", "travel")
e.w.mobs = {mob(1, 105)}
assert(e.step().can_engage and not e.held and e.audit.escort_blocked > 0)
e.w.mobs[2] = mob(2, 90)
e.order.coord_entry = true
assert(not e.step().can_engage and not e.held)
e.order.coord_entry, e.move.applied_version = nil, 0
assert(not e.step().can_engage and not e.held)
e.move.applied_version = 1
assert(e.step().target_id == 2 and e.attack.tactic == "escort" and e.attack.target_scope == "primary")
e = setup(100, "primary", "travel")
e.task.avoid_damage = false
e.w.mobs = {mob(1, 105)}
assert(not e.step().can_engage and not e.held)

-- 群攻顺带覆盖的异种怪不能跨区给技能评分加权。
e = setup(100, "primary")
e.task.mob_ids, e.task.skill_id, e.task.area_skill_id = "100101", 2001005, 2111002
e.c.job = 212
e.c.skills[2001005] = {level = 20, resource = {mpCon = 20, mad = 40, attackCount = 2}}
e.c.skills[2111002] = {level = 5, resource = {mpCon = 24, mad = 70, mobCount = 6}}
e.w.mobs = {mob(1, 75), mob(2, 100, 100100)}
assert(e.step().tactic == "single" and e.held == 2001005)
e.w.mobs[2] = mob(2, 95, 100100)
assert(e.step(1.2).tactic == "area" and e.held == 2111002)

local function thief(cut, scope)
    local t = setup(cut, scope)
    t.c.job, t.c.on_rope = 400, false
    t.c.attack_profile = {family = "swordOL", weapon_id = 1472061, action_set = 7, move_action = 4}
    t.c.skills = {[4001344] = {level = 10, resource = {mpCon = 11, damage = 100, bulletCount = 2}}}
    t.c.movement, t.c.physics = {max_jump_height = 77}, {velocity = {x = 0, y = 0}}
    t.w.inventory_info = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1472061}},
        items = {{item_id = 2070015, quantity = 4}}}
    return t
end

-- 物理投射不能把非本区对象加入可替选名单，仍检查完整场景内的遮挡。
e = thief(170, "primary")
e.w.mobs = {mob(1, 150), mob(2, 180)}
e.step()
assert(e.casts == 0)
e.w.mobs[2] = nil
e.order.version, e.move.hunt_version, e.move.applied_version = 2, 2, 2
assert(e.step().target_id == 1 and e.held == 4001344)
e = thief(150, "edge")
e.task.mob_ids = "100101"
e.w.mobs = {mob(1, 165), mob(2, 151, 100100)}
e.step()
assert(e.casts == 0)

-- 初升时目标仍在技能窗口，却越过分界线；必须撤下跳镖请求和目标。
for _, x in ipairs({69, 70}) do
    e = thief(70, "primary")
    e.w.mobs = {mob(7, 69)}
    e.w.mobs[1].attack_rect.top = 48
    local launch = e.step()
    assert(launch.jump_id and launch.scope_seq == 3 and launch.coord_revision == 4)
    e.move.phase, e.move.jump_id, e.move.target_id = "jump_throw", launch.jump_id, 7
    e.c.on_ground, e.c.physics.velocity.y, e.c.y = false, -350, 62
    e.w.mobs[1].x = x
    s = e.step(.03)
    if x == 69 then
        assert(e.held == 4001344 and e.attack.tactic == "jump_throw")
    else
        assert(e.casts == 0 and not s.jump_id and s.target_id == 0)
    end
end
-- 位置不变而上下换层也要撤键；借道层、飞行怪、离地与越出闭区间均不接战。
nav.platforms[2] = {index = 2, left = -500, right = 980, segments = {-500, 980, 140, 140}}
local function platform_session(phase)
    local e = setup(100, "primary", phase)
    e.a.x_min, e.a.x_max, e.a.x_max_inclusive, e.a.assist_px = nil, nil, nil, nil
    e.a.platforms, e.a.terrain_version = "1:-25:90", require("lib.hunt.geometry").version(nav)
    e.order.x, e.order.y = 90, 100
    e.w.mobs = {mob(1, 90), mob(2, 89, nil, 140), mob(3, 91)}
    return e
end
e = platform_session()
e.task.skill_id = 2001004
assert(e.step().target_id == 1 and e.held == 2001004)
assert(e.attack.platform == 1 and e.attack.target_platform == 1 and e.audit.primary_violations == 0)
e.w.mobs[1] = mob(1, 90, nil, 140)
assert(e.step().phase == "area_empty" and not e.held)
e.w.mobs[1] = mob(1, 90)
e.w.mobs[1].can_fly = true
assert(e.step().phase == "area_empty" and not e.held)
e.w.mobs[1].can_fly, e.c.y = false, 140
assert(e.step().reason == "outside_band" and not e.held)
e.c.y, e.c.on_ground = 100, false
assert(e.step().reason == "outside_band" and not e.held)
e.c.on_ground = true
assert(e.step().target_id == 1 and e.held)
e.a.terrain_version = "t1-00000000"
assert(e.step().phase == "waiting_directive" and not e.held)
e = platform_session("travel")
e.c.y = 140
assert(e.step().reason == "outside_band" and not e.held)
e.c.y, e.order.y = 100, 140
assert(e.step().phase == "waiting_directive" and not e.held)
print("combat band: live targets, stance, area, escort, obstruction, jump and audit ok")
