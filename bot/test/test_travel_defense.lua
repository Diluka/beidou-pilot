-- 同一导航 Goal 下运行真实调度、移动、战斗和射程判定；只替换现场及输入边界。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local protocol = require("lib.agent.protocol")
local scheduler = require("lib.agent.scheduler")
local navigate = require("lib.agent.navigate_handler")
local movement = require("lib.movement.executor")
local combat = require("lib.combat.executor")
local skills = require("lib.combat.skills")
local range = require("lib.hunt_range")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.terrain_left, nav.terrain_right = -500, 980
nav.platforms = {
    {index = 1, left = -500, right = 980, open_left = true, open_right = true, segments = {-500, 980, 100, 100}},
    {index = 2, left = -500, right = 980, open_left = true, open_right = true, segments = {-500, 980, 60, 60}},
}
nav.ropes, nav.walls = {}, {}
for key in pairs(nav.candidates) do nav.candidates[key] = {} end
local function mob(id, x, y)
    y = y or 100
    return {object_id = id, x = x, y = y, active = true,
        attack_rect = {left = x - 16, right = x + 16, top = y - 30, bottom = y}}
end
local function route(skill, x, platform)
    local c = {x = x or -400, y = 100, hp = 200, mp = 100, job = 200, on_ground = true, action_idle = true,
        magic_origin_is_caster = true, skills_complete = true, skills = {
            ["2001004"] = {level = 1, resource = {mpCon = 6, mad = 20}},
            ["2001005"] = {level = 20, resource = {mpCon = 20, mad = 40, attackCount = 2}},
        }}
    local world = {map_id = 1, scene_generation = 8, character = c, ready = true, monsters_complete = true, mobs = {}}
    local s = scheduler.new({handlers = {navigate = navigate}})
    local g = assert(scheduler.submit_goal(s, {kind = "navigate", request_id = "move-1", target = {
        kind = "platform", platform = platform or 1, map_id = 1, avoid_damage = true, combat_skill_id = skill,
    }}, 0))
    local env = {c = c, world = world, facts = {}, events = {}, now = 0, casts = {}, face = "right", clear = true}
    local queue, m, b = {}, {}, {}
    env.observe = function() return world end
    env.scene = function() return {terrain = {status = "available", navigation = nav}} end
    env.navigation = function() return nav end
    env.facing = function() return env.face end
    env.aim, env.resolve = range.aim, skills.choose
    env.attack_terrain = function() return function() return env.clear end end
    env.read = function(topic) return env.facts[topic] end
    env.publish = function(topic, value)
        assert(protocol.flat(value)); env.facts[topic] = {value = value}; return true
    end
    env.event = function(topic, value)
        queue[#queue + 1] = {topic = topic, value = value}; env.events[topic] = value
    end
    env.poll = function() local batch = queue; queue = {}; return {events = batch} end
    local move_api = {
        move = function(direction) env.direction = direction; return true end,
        jump = function(active) env.jumped = active ~= false; return true end,
        stop = function(scope) assert(scope == "owned"); env.direction, env.jumped = nil, false end,
    }
    local fight_api = {skill = function(id)
        env.current = id
        if id then env.casts[#env.casts + 1] = id end
        return true
    end}
    function env.fight()
        env.player = fight_api
        assert(combat.step(b, env))
        return env.facts[protocol.state_topic("combat")].value
    end
    function env.step()
        env.now = env.now + 1/30
        assert(scheduler.step(s, env))
        env.player = move_api
        assert(movement.step(m, env))
        return env.fight()
    end
    function env.cancel() scheduler.cancel_goal(s, g, env.now); env.step() end
    function env.status() return scheduler.goal_status(s, g).state end
    return env
end

-- 一开始前方无怪、身后有怪、相邻层有怪，都不应提前终止或回头；途中再出现的威胁会交战。
local e = route()
e.world.mobs = {mob(1, -460), mob(2, -220, 60)}
for _ = 1, 35 do e.c.x = e.c.x + 4; assert(e.step().reason == "route_clear") end
assert(e.direction == "right" and #e.casts == 0 and e.status() == "active")
e.world.mobs = {mob(1, -315), mob(2, -140, 60), mob(3, -249), mob(4, -50)}
local status = e.step()
assert(status.target_id == 4 and status.request_id == "move-1" and e.current == 2001005 and e.direction == "right")
-- 三次施法各自短暂停步，不算连续卡住；同一位置反复交战不可挤掉行走。
for i = 1, 3 do
    e.c.action_idle = false
    for _ = 1, 25 do e.step(); assert(not e.current and e.direction == "right") end
    e.c.action_idle = true
    for _ = 1, 8 do e.step() end
    assert(#e.casts == i and not e.events["movement.replan"])
    e.c.x = e.c.x + 80
    e.world.mobs = {mob(10+i, e.c.x+140)}
    e.step()
end
assert(#e.casts == 4)
e.c.x, e.c.hp = 120, 190
e.world.mobs = {mob(44, 265)}
e.step()
assert(not e.current and e.direction == "right", "do not attack beyond the destination")
e.c.x, e.c.hp = 160, 195
e.step()
e.c.x, e.c.hp = 238, 190
e.step(); e.step()
assert(e.status() == "done" and not e.current and not e.direction)
assert(e.events["movement.result"].hp_loss == 15 and e.events["combat.result"].status == "cancelled")

-- 不同位置的短暂阻塞不共用连续失败次数（实测三段之间曾正常走过百余像素）。
e = route()
for _ = 1, 3 do
    for _ = 1, 21 do e.step() end
    assert(e.status() == "active" and e.events["movement.replan"].reason == "no_progress")
    e.c.x = e.c.x + 100
    e.step()
end
e.c.x = 240; e.step(); e.step(); assert(e.status() == "done")

-- 当前路段是唯一授权；旧任务、换场、离地和关键动作都不能沿用上次的方向。
e = route(2001004, 560)
e.face = "left"
e.step()
local topic = protocol.state_topic("movement")
local fact = e.facts[topic]
e.world.mobs = {mob(5, 400)}
e.facts[topic] = nil
e.fight()
for key, invalid in pairs({goal_id = "g0", request_id = "old", scene_generation = 9, map_id = 2,
    phase = "stopped", platform = 2, walk_to = false}) do
    local old = fact.value[key]
    fact.value[key] = invalid; e.facts[topic] = fact; e.fight(); fact.value[key] = old
end
e.c.on_ground = false; e.fight(); e.c.on_ground = true
e.face = "right"; e.fight(); e.face = "left"
e.world.monsters_complete = false; e.fight(); e.world.monsters_complete = true
assert(#e.casts == 0)
e.c.mp = 4
assert(e.step().reason == "mp_insufficient" and e.direction == "left")
e.c.mp, e.clear = 100, false
assert(e.step().reason == "terrain_blocked" and not e.current)
e.clear = true; e.step()
assert(e.current == 2001004 and e.direction == "left")
e.cancel()
assert(e.status() == "cancelled" and not e.current and not e.direction)

-- 走路时直接投射；出手动画使角色暂时停步，移动执行体不因此放开方向。
local function thief()
    local t = route()
    t.c.job, t.c.attack_profile = 400, {family = "swordOL", weapon_id = 1472061, action_set = 7, move_action = 2}
    t.c.skills = {["4001344"] = {level = 10, resource = {mpCon = 11, damage = 100, bulletCount = 2}}}
    t.world.inventory_info = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1472061}},
        items = {{item_id = 2070015, quantity = 4}}}
    t.world.mobs = {mob(9, -240)}
    return t
end
e = thief()
assert(e.step().phase == "engaged" and e.direction == "right" and e.current == 4001344)
e.c.action_idle, e.c.attack_profile.move_action = false, 8
for _ = 1, 24 do e.step(); assert(e.direction == "right" and not e.current) end
e.c.action_idle, e.c.x = true, -350
assert(e.step().phase == "engaged" and e.current == 4001344 and e.direction == "right")
e = thief()
for _ = 1, 15 do e.step() end
assert(e.direction == "right" and #e.casts == 1)
e.c.action_idle = false
for _ = 1, 200 do e.step() end
assert(e.status() == "failed" and e.events["movement.result"].reason == "no_progress")

-- 当前地面行走段前方的飞行目标无需脚下平台。不能折返、追出终点或无视实际弹道。
e = route(2001004, 0)
e.world.mobs = {mob(30, -100, 80), mob(31, 245, 80), mob(32, 110, -35), mob(33, 120, 80)}
for i = 1, 3 do e.world.mobs[i].can_fly = true end
assert(e.step().reason == "route_clear" and e.direction == "right")
e.world.mobs[4].can_fly, e.clear = true, false
assert(e.step().reason == "terrain_blocked" and e.direction == "right" and not e.current)
e.clear = true
assert(e.step().target_id == 33 and e.current == 2001004 and e.direction == "right")
assert(e.events["combat.attack"].can_fly and e.events["combat.attack"].target_y == 80)
e.cancel()
assert(e.status() == "cancelled" and not e.current and not e.direction)

-- 离起跳点尚远时就能攻击落点上的怪；同层别处的怪不引起追击。助跑后撤下意图。
do
    nav.candidates.jumpup = {1, 2, -195, -195, 40}
    local approach = route(2001005, -400, 2)
    approach.world.mobs = {mob(31, -250, 60), mob(32, -190, 60), mob(33, -180, 100)}
    assert(approach.step().target_id == 32 and approach.current == 2001005 and approach.direction == "right")
    approach.c.x = -195
    approach.step()
    assert(not approach.current and not approach.direction)
end
-- 同一调度链上，战斗未授权时不得起跳；已有授权也不能跨取消或场景沿用。
nav.platforms[2], nav.candidates.jumpup = nil, {}
for _, mode in ipairs({"cancel", "lost", "change", "cast"}) do
    local run = route()
    local c = run.c
    run.character = c
    c.job, c.on_rope, c.buffs_status, c.buffs = 411, false, "ok", {}
    c.movement = {model="v17_normal_continuous_v1", max_speed=125, max_jump_height=77, effective_speed=100, effective_jump=100}
    c.skills = {["4111006"]={level=20,resource={mpCon=13}}}
    for i=1,11 do
        run.real_now = i/30
        if mode=="lost" then run.facts[protocol.state_topic("combat")]={value={}} end
        if mode=="change" and i==3 then c.movement.max_speed=175 end
        run.step()
        c.x=c.x+4
        if run.jumped then break end
    end
    if mode=="cast" then
        assert(run.jumped and run.events["movement.quote"].skill_id==4111006)
        c.on_ground,c.y=false,65
        for _=1,5 do run.real_now=run.real_now+0.035; run.step() end
        assert(#run.casts==1 and run.casts[1]==4111006)
    elseif mode=="cancel" then assert(run.jumped)
    else assert(not run.jumped and not run.current) end
    run.cancel()
    assert(not run.current and not run.direction and not run.jumped)
end
print("travel defense coordination tests passed")
