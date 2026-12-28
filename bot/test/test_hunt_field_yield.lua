-- 正式 Hunt 指挥、选场、导航估价和实战反馈。只模拟现场与两个执行体的版本回执。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local handler = require("lib.agent.hunt_handler")
local orders = require("lib.agent.hunt_order")
local protocol = require("lib.agent.protocol")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms, nav.walls, nav.ropes, nav.terrain_right = {}, {}, {}, 1600
for key in pairs(nav.candidates) do nav.candidates[key] = {} end
for i, y in ipairs({100, 350}) do
    local right = i == 1 and 400 or 1600
    nav.platforms[i] = {index = i, left = 0, right = right, open_left = true, open_right = true,
        segments = {0, right, y, y}}
end
local function mob(id, x, y, kind)
    return {object_id = id, template_id = kind or 10, x = x, y = y, hp_source = "server_mob_hp",
        hp_sequence = 1, hp_percent = 100, attack_rect = {left = x-12, right = x+12, top = y-30, bottom = y}}
end
local function scenario(y)
    local c = {id = 7, x = 150, y = y, hp = 100, max_hp = 100, on_ground = true, magic_origin_is_caster = true,
        job = 200, mp = 150, skills_complete = true, skills = {[2001005] = {level = 20, resource = {mpCon = 20, mad = 40}}}}
    local goal = {id = "goal", tasks = {"move", "fight"}, spec = {request_id = "hunt", map_id = 1, character_id = 7,
        scene_generation = 8, hp_floor = 0.3, mob_ids = "10"}}
    handler.start(goal)
    local world = {character = c, mobs = {}, monsters_complete = true, map_id = 1, scene_generation = 8, ready = true}
    for i = 1, 9 do world.mobs[i] = mob(i, 245 + i * 6, 100) end
    local scene = {terrain = {status = "available", navigation = nav, monster_spawns = {{x=200,y=100,template_id=10}},
        portals = {{index=1, name="stairs", type=2, x=150, y=349, target_map_id=1, target_name="roof"},
            {index=2, name="roof", type=1, x=150, y=99, target_map_id=999999999, target_name=""}}}}
    local env = {now = 0, character = c, visits = {}, mobs = world.mobs, observe = function() return world end,
        scene = function() return scene end, movement = function() return {max_speed = 125} end}
    local order, move, fight
    function env.read(topic)
        if topic == protocol.state_topic("movement") then return {value = move} end
        if topic == protocol.state_topic("combat") then return {value = fight} end
    end
    function env.publish(topic, value) if topic == orders.TOPIC then order = value end; return true end
    function env.event(topic, value)
        if topic == "hunt.visit" then env.visits[#env.visits+1] = value end
    end
    function env.step(dt, phase, movement, id)
        env.now = env.now + dt
        if order then
            move = {request_id = "hunt", goal_id = "goal", task_id = "move", hunt_version = order.version,
                phase = movement or "holding", can_redirect = c.on_ground and movement ~= "finishing"}
            fight = {request_id = "hunt", goal_id = "goal", task_id = "fight", hunt_version = order.version,
                phase = phase or "area_empty", target_id = id or 1, attacks = env.attacks}
            if phase == "positioning" then fight.x, fight.y = 150, 350 end
        end
        assert(not handler.update(goal, env))
        return order
    end
    function env.select()
        assert(env.step(0).reason == "nearby")
        env.step(0.5)
        return env.step(0.5)
    end
    return env
end

-- 上台接战后实际只磨掉一小截血，补血不抵销已发生的损失；落地即重新比较，不能先重复上台。
local e = scenario(350)
e.mobs[10] = mob(10, 920, 350)
local first = e.select()
assert(first.phase == "travel" and first.platform == 1 and first.count == 9)
e.character.y = 100
assert(e.step(3, "waiting_position", "arrived").phase == "fight")
e.step(0.1, "engaged")
e.character.hp = 80
e.mobs[1].hp_sequence, e.mobs[1].hp_percent = 2, 95
e.step(0.2, "engaged")
e.character.hp = 95
e.step(0.1, "engaged")
e.character.hp, e.character.on_ground = 85, false
e.step(0.1, "waiting_position")
e.character.y, e.character.on_ground = 350, true
assert(e.step(0.5, "positioning", "finishing").phase == "fight" and #e.visits == 0)
local lower = e.step(0.25, "positioning")
assert(lower.phase == "travel" and lower.platform == 2 and lower.count == 1)
local v = assert(e.visits[1])
assert(#e.visits == 1 and v.lost and not v.failed and v.platform == 1 and v.loss == 30 and v.progress == 0.05)
assert(v.travel == 3 and math.abs(v.fight - 0.5) < 0.001 and v.recovery == 0.75)

-- 收益折算独立于暂缓：同样九对四，经历低效接战后即使已可重试，也改去近处的小群。
for _, experienced in ipairs({false, true}) do
    e = scenario(350)
    if experienced then
        assert(e.select().platform == 1)
        e.character.y = 100
        e.step(3, "waiting_position", "arrived")
        e.step(0.1, "engaged")
        e.mobs[1].hp_sequence, e.mobs[1].hp_percent = 2, 95
        e.step(7.9, "engaged")
        e.character.y = 350
        assert(e.step(0.1, "positioning").phase == "wait")
    end
    for i = 10, 13 do e.mobs[i] = mob(i, 860 + i * 6, 350) end
    local selected = experienced and e.step(15) or e.select()
    assert(selected.platform == (experienced and 2 or 1))
end

-- 附近直接接战，没有去程。不能把另一个实例的低血量、非主攻怪或出生点当成收益。
e = scenario(100)
e.mobs[10] = mob(10, 180, 350, 20)
e.step(0)
e.step(0.1, "engaged")
e.mobs[2].hp_sequence, e.mobs[2].hp_percent = 2, 20
e.step(0.2, "engaged", nil, 2)
e.character.y = 350
assert(e.step(3, "positioning").phase == "wait")
v = e.visits[1]
assert(v.lost and v.travel == 0 and v.recovery == 0 and v.progress == nil)
assert(e.step(2.1).phase == "wait")
assert(e.step(1.5).phase == "travel" and #e.visits == 1)
-- 再次失足暂缓更久；无候选不结束任务，恢复后仍可回去。
e.character.y = 100
e.step(1, "waiting_position", "arrived")
e.step(0.1, "engaged")
e.character.y = 350
assert(e.step(1, "positioning").phase == "wait")
assert(e.step(2.5).phase == "wait" and #e.visits == 2)
assert(e.step(5).phase == "travel")

-- 战斗先提出了去别层的站位，再换层；不是被打落。
e = scenario(100)
e.step(0)
e.step(0.1, "engaged")
e.step(0.5, "positioning")
e.character.y = 350
assert(e.step(0.5, "positioning").phase == "travel")
assert(#e.visits == 1 and not e.visits[1].lost and not e.visits[1].failed)

-- 出手回执到达时已经离地。即使重试期限已过，也不能拿最后一点生命余量冒险。
for _, change in ipairs({"recover", "skill"}) do
    e = scenario(100)
    e.step(0)
    e.character.hp, e.character.on_ground = 35, false
    e.step(0.1, "engaged")
    e.character.y, e.character.on_ground = 350, true
    assert(e.step(0.3, "positioning").phase == "wait")
    assert(e.visits[1].loss == 65 and e.visits[1].lost)
    assert(e.step(1).phase == "wait")
    if change == "recover" then
        e.character.hp = 100
    else
        e.character.skills = {[2001004] = {level = 1, resource = {mpCon = 6, mad = 20}}}
    end
    assert(e.step(0.5).phase == "travel")
end

-- 路线走不通只结算一次去程，不能虚构接战和掉落。
e = scenario(350)
assert(e.select().phase == "travel")
assert(e.step(2, "waiting_position", "blocked").phase == "wait")
v = e.visits[1]
assert(v.failed and not v.lost and v.travel == 2 and v.fight == 0 and v.recovery == 0)
assert(e.step(1).phase == "wait" and #e.visits == 1)

-- 第一次出手和被推离都在两个调度拍之间；最新的战斗状态已不再是 engaged。
e = scenario(350)
e.attacks = 2
e.select()
e.character.y = 100
e.step(2, "waiting_position", "arrived")
e.character.on_ground, e.attacks = false, 3
e.step(0.1, "waiting_position")
e.character.y, e.character.on_ground = 350, true
assert(e.step(0.4, "positioning").phase == "wait")
assert(e.visits[1].lost and e.visits[1].progress == nil)

-- 已到接战台，尚在转身就被打落。不能等首次出手才记账，否则会连续回头爬同一台。
e = scenario(350)
e.mobs[10] = mob(10, 920, 350)
local selected = e.select()
for _ = 1, 5 do
    assert(selected.phase == "travel" and selected.platform == 1 and selected.count == 9)
    e.character.y = 100
    assert(e.step(3, "waiting_position", "arrived").phase == "fight")
    e.step(0.1, "need_facing")
    e.character.hp, e.character.on_ground = e.character.hp - 8, false
    e.step(0.1, "waiting_position")
    e.character.y, e.character.on_ground = 350, true
    selected = e.step(0.5, "positioning")
    if selected.platform ~= 1 then break end
end
assert(selected.platform == 2 and selected.count == 1, ("hp=%d visits=%d"):format(e.character.hp, #e.visits))
v = e.visits[1]
assert(#e.visits == 1 and v.lost and not v.failed and v.loss == 8 and v.platform == 1 and v.progress == nil)
assert(v.travel == 3 and math.abs(v.fight - 0.2) < 0.001 and v.recovery == 0.5)

-- 一条横向路线走不通只避开原窗口；脚边同台另一群仍可选。
e = scenario(350)
for i = 1, 9 do e.mobs[i] = mob(i, 920 + i * 5, 350) end
assert(e.select().phase == "travel")
e.mobs[10] = mob(10, 250, 350)
selected = e.step(6, "waiting_position", "blocked")
assert(selected.phase == "fight" and selected.platform == 2 and selected.count == 1)
assert(#e.visits == 1 and e.visits[1].failed and e.visits[1].travel == 6)

-- 动身后上层被清空，正常改去下层，不能把放弃的路线当成到达失败。
e = scenario(350)
assert(e.select().platform == 1)
for i = 1, 9 do e.mobs[i].active = false end
e.mobs[10] = mob(10, 920, 350)
e.step(0.5, "waiting_position", "executing")
assert(e.step(0.5, "waiting_position", "executing").platform == 2 and #e.visits == 0)

-- 离台后队友继续打旧怪，或同一怪血条中间缺样，不能把其余血量计入刚结束的战斗。
for _, gap in ipairs({"air", "finishing", "sample", "target"}) do
    e = scenario(350)
    e.mobs[10] = mob(10, 920, 350)
    assert(e.select().platform == 1)
    e.character.y = 100
    e.step(3, "waiting_position", "arrived")
    e.step(0.1, "engaged")
    e.mobs[1].hp_percent, e.mobs[1].hp_sequence = 90, 2
    e.step(0.1, "engaged")
    e.step(0.1, "engaged", nil, 2)
    if gap == "sample" then
        e.mobs[2].hp_percent, e.mobs[2].hp_sequence = nil, nil
        e.step(0.1, "engaged", nil, 2)
    end
    if gap ~= "finishing" then e.mobs[2].hp_percent, e.mobs[2].hp_sequence = 10, 2 end
    if gap == "sample" then e.step(0.1, "engaged", nil, 2) end
    if gap == "target" then e.step(0.1, "need_facing", nil, 3) end
    e.character.on_ground = false
    e.step(0.1, "waiting_position", nil, 2)
    e.character.y, e.character.on_ground = 350, true
    e.step(0.2, "positioning", "finishing", 3)
    e.mobs[2].hp_percent, e.mobs[2].hp_sequence = 10, 2
    selected = e.step(0.3, "positioning", nil, 3)
    assert(e.visits[1].progress == 0.1 and selected.platform == 2, gap)
end
print("hunt field yield ok")
