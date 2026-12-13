-- 用真实 V17 射程、两套执行体和同一份共享事实复现贴身不出手，只有场景和输入是替身。
local skills = require("lib.combat.skills")
local combat = require("lib.combat.executor")
local movement = require("lib.movement.executor")
local handler = require("lib.agent.attack_handler")
local range = require("lib.hunt_range")
local protocol = require("lib.agent.protocol")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms = {{index = 1, left = -700, right = 700, open_left = true, open_right = true,
    segments = {-700, 700, 100, 100}}}
nav.terrain_left, nav.terrain_right = -700, 700
nav.ropes, nav.walls = {}, {}
for key in pairs(nav.candidates) do nav.candidates[key] = {} end
local inventory = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1472061}},
    items = {{item_id = 2070015, quantity = 50}}}
local c = {x = 100, y = 100, hp = 200, max_hp = 200, mp = 60, job = 400, on_ground = true, action_idle = true,
    skills = {["4000001"] = {level = 8, resource = {range = 200}},
        ["4001344"] = {level = 16, name = "双飞斩", resource = {mpCon = 14, damage = 130, bulletCount = 2}}},
    skills_complete = true,
    attack_profile = {family = "swordOL", weapon_id = 1472061, action_set = 7, move_action = 4}}
local shot = assert(skills.choose(c, inventory))
assert(shot.skill_id == 4001344 and shot.mp_cost == 14 and shot.effects[1].geometry.far_x == 400)
assert(select(2, skills.choose(c, inventory, 4001334)) == "skill_not_learned")
inventory.items[1].quantity = 1
assert(select(2, skills.choose(c, inventory)) == "projectile_ammo_unverified")
inventory.items[1].quantity = 50
c.mp = 13
assert(select(2, skills.choose(c, inventory, 4001344)) == "mp_insufficient")
c.mp = 60
local mage = {job = 200, mp = 30, skills_complete = true, skills = {
    ["2001004"] = {level = 1, resource = {mpCon = 6, mad = 20}},
    ["2001005"] = {level = 20, name = "魔法双击", resource = {mpCon = 20, mad = 40, attackCount = 2}},
    ["2001002"] = {level = 5, resource = {mpCon = 20}}}}
local options = {}
assert(skills.choose(mage, nil, nil, options).skill_id == 2001005 and #options == 2)
assert(skills.choose(mage, nil, 2001004).skill_id == 2001004)
-- 名字独立于数值；修改当前等级的资源必须立即影响排序，不能回退到生成表。
local bolt = mage.skills["2001004"]
bolt.resource.mad = 81
assert(skills.choose(mage).skill_id == 2001004)
bolt.resource.mad = 20
local claw = mage.skills["2001005"]
local row = claw.resource
claw.resource = nil
assert(select(2, skills.choose(mage, nil, 2001005)) == "skill_resource_unavailable")
assert(skills.choose(mage).skill_id == 2001004)
bolt.resource.mpCon = nil
assert(select(2, skills.choose(mage)) == "skill_resource_unavailable")
claw.resource, bolt.resource.mpCon = row, 6
mage.mp = 6
assert(skills.choose(mage).skill_id == 2001004 and select(2, skills.choose(mage, nil, 2001005)) == "mp_insufficient")
mage.skills = {}
assert(select(2, skills.choose(mage)) == "no_attack_skill")
local novice = {job = 0, skills = {}, skills_complete = true, attack_profile = {family = "mace", weapon_id = 1322005, action_set = 1}}
assert(skills.choose(novice, {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1322005}}}).action == "attack")

-- Hunt 的双槽来自同一份实时资源。单攻的段数不扩大目标数；任意手选都禁止自动补槽。
do
    local fire = {job = 212, mp = 50, skills_complete = true, skills = {
        [2001004] = bolt, [2001005] = claw,
        [2111002] = {level = 1, name = "末日烈焰", resource = {mpCon = 21, mad = 60, mobCount = 6}},
        [2121005] = {level = 1, resource = {mpCon = 12, mad = 50, mobCount = 3}},
        [2001002] = {level = 1, resource = {mpCon = 3}},
    }}
    local menu, by_id = {}, {}
    local pair = assert(skills.loadout(fire, nil, {}, menu))
    for _, choice in ipairs(menu) do by_id[choice.id] = choice end
    assert(#menu == 4 and by_id[2001005].kind == "single" and by_id[2111002].kind == "area")
    assert(not by_id[2111002].unavailable_reason and by_id[2111002].name == "末日烈焰")
    assert(by_id[2121005].unavailable_reason == "skill_range_unverified")
    assert(pair.single.skill_id == 2001005 and pair.single.mob_count == 1 and pair.single.power == 80)
    assert(pair.area.skill_id == 2111002 and pair.area.mob_count == 6 and pair.area.power == 60)
    assert(pair.area.mp_cost == 21 and pair.area.hp_cost == 0 and pair.area.effects[1].geometry.max_x == 110)
    assert(skills.choose(fire).skill_id == 2001005)
    assert(select(2, skills.choose(fire, nil, 2111002)) == "skill_range_unverified")
    local only = assert(skills.loadout(fire, nil, {area_skill_id = 2111002}))
    assert(only.area.skill_id == 2111002 and not only.single)
    only = assert(skills.loadout(fire, nil, {skill_id = 2001004}))
    assert(only.single.skill_id == 2001004 and not only.area)
    local spec = {skill_id = 2001005, area_skill_id = 2111002}
    fire.mp = 20
    pair = assert(skills.loadout(fire, nil, spec))
    assert(not pair.area and pair.single.skill_id == 2001005)
    assert(select(2, skills.loadout(fire, nil, {area_skill_id = 2111002})) == "mp_insufficient")
    fire.mp = 10
    assert(select(2, skills.loadout(fire, nil, spec)) == "mp_insufficient")
    assert(skills.loadout(fire, nil, {}).single.skill_id == 2001004)
    fire.mp = 50
    local area = fire.skills[2111002]
    area.level, area.resource = 30, {mpCon = 50, mad = 120, mobCount = 6}
    pair = assert(skills.loadout(fire, nil, spec))
    assert(pair.single and pair.area.power == 120 and pair.area.effects[1].geometry.max_x == 200)
    assert(select(2, skills.loadout(fire, nil, {skill_id = 2111002})) == "skill_kind_mismatch")
    assert(select(2, skills.loadout(fire, nil, {skill_id = 2001004, area_skill_id = 2001005})) == "skill_kind_mismatch")
    assert(select(2, skills.loadout(fire, nil, {skill_id = 2001004, area_skill_id = 2321008})) == "skill_not_learned")
    assert(select(2, skills.loadout(fire, nil, {skill_id = 2001004, area_skill_id = 2121005})) == "skill_range_unverified")
    area.level = 31
    assert(select(2, skills.loadout(fire, nil, spec)) == "skill_level_unverified")
    area.level = 30
    fire.job = 222
    assert(select(2, skills.loadout(fire, nil, spec)) == "job_mismatch")
    fire.job = 211
    area.resource.mobCount, area.resource.attackCount = nil, 6
    assert(select(2, skills.loadout(fire, nil, spec)) == "skill_resource_unavailable")
    area.resource = nil
    menu = {}
    assert(not skills.loadout(fire, nil, {}, menu).area)
    for _, choice in ipairs(menu) do by_id[choice.id] = choice end
    assert(#menu == 4 and by_id[2111002].kind == "area" and by_id[2111002].unavailable_reason == "skill_resource_unavailable")
    assert(select(2, skills.loadout(fire, nil, spec)) == "skill_resource_unavailable")
    local bishop = {job = 232, mp = 3500, skills_complete = true, skills = {
        [2321008] = {level = 30, resource = {mpCon = 3500, mad = 670, mobCount = 15}},
    }}
    pair = assert(skills.loadout(bishop, nil, {}))
    assert(not pair.single and pair.area.skill_id == 2321008 and pair.area.mob_count == 15)
    assert(pair.area.effects[1].geometry.min_y == -350 and pair.area.effects[1].facing == "independent")
    bishop.job = 231
    assert(select(2, skills.loadout(bishop, nil, {area_skill_id = 2321008})) == "job_mismatch")
end

-- 消耗后恰到生命下限也不能用。手选群攻不能偷换单攻；双槽或自动可回退，并随血量恢复。
do
    local mace = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1322005}}}
    local warrior = {job = 100, hp = 38, max_hp = 100, mp = 10, skills_complete = true,
        attack_profile = novice.attack_profile, skills = {
            [1001004] = {level = 1, resource = {mpCon = 4, damage = 108}},
            [1001005] = {level = 1, resource = {mpCon = 6, hpCon = 8, damage = 72, mobCount = 6}},
        }}
    local both = {skill_id = 1001004, area_skill_id = 1001005, hp_floor = 0.3}
    local only = {area_skill_id = 1001005}
    assert(select(2, skills.loadout(warrior, mace, only)) == "hp_floor")
    local pair = assert(skills.loadout(warrior, mace, both))
    assert(pair.single and not pair.area and not skills.loadout(warrior, mace, {}).area)
    only.hp_floor = 0.2
    assert(skills.loadout(warrior, mace, only).area.hp_cost == 8)
    warrior.hp = 39
    pair = assert(skills.loadout(warrior, mace, both))
    assert(pair.area.mob_count == 6 and pair.area.weapon_id == 1322005 and pair.single.mob_count == 1)
    warrior.skills[1001004].resource.mpCon, warrior.mp = 8, 6
    pair = assert(skills.loadout(warrior, mace, both))
    assert(pair.area and not pair.single)
    warrior.skills[1001005].resource.hpCon = nil
    assert(select(2, skills.loadout(warrior, mace, both)) == "skill_resource_unavailable")
    warrior.skills[1001005].resource.hpCon = 8
    warrior.attack_profile = nil
    assert(select(2, skills.loadout(warrior, mace, only)) == "skill_range_unverified")
    local basic = assert(skills.loadout(novice, mace, {}))
    assert(not basic.area and basic.single.action == "attack" and basic.single.mob_count == 1)
end

-- 飞镖消耗与段数独立，发射两枚不代表能打两个目标。
inventory.items[1].quantity, c.skills["4001344"].resource.bulletConsume = 1, 1
local stars = assert(skills.loadout(c, inventory, {})).single
assert(stars.power == 260 and stars.mob_count == 1)
inventory.items[1].quantity, c.skills["4001344"].resource.bulletConsume = 50, nil

local function monster(id, x)
    return {object_id = id, x = x, y = 100, active = true, attack_rect = {left = x-18, right = x+20, top = 74, bottom = 100}}
end
local world = {map_id = 1, scene_generation = 1, ready = true, character = c, inventory_info = inventory,
    mobs = {monster(7, 113)}, monsters_complete = true}
local facts, events, direction, facing, casts = {}, {}, nil, "right", {}
local env = {
    now = 0, observe = function() return world end, facing = function() return facing end,
    navigation = function() return nav end,
    scene = function() return {terrain = {status = "available", navigation = nav}} end,
    attack_terrain = function() return function(skill, id, _, far)
        assert(skill == 4001344 and far == 400 and id == world.mobs[1].object_id)
        return true
    end end,
    resolve = skills.choose, aim = range.aim,
    publish = function(topic, value) assert(protocol.flat(value)); facts[topic] = value end,
    read = function(topic) return facts[topic] and {value = facts[topic]} end,
    event = function(topic, value) events[topic] = value end,
    player = {
        move = function(d) direction = d; return true end, stop = function() direction = nil end,
        attack = function() error("a thief must not fall back to a basic attack") end,
        skill = function(id) if id then casts[#casts + 1] = id end; return true end,
    },
}
local move_state, fight_state = {}, {}
local function start(id, requested)
    local tasks = handler.start({spec = {positioning = true, skill_id = requested, request_id = id,
        directive = {mode = "area_continuous", region_left = -100, region_right = 300,
            region_top = -20, region_bottom = 220, map_id = 1}}})
    for _, task in ipairs(tasks) do
        local p = task.params
        p.executor, p.task_id, p.goal_id = task.executor, id .. task.executor, id
        facts[protocol.task_topic(task.executor)] = p
    end
end
local function step(dt)
    env.now = env.now + (dt or 0.05)
    assert(combat.step(fight_state, env))
    assert(movement.step(move_state, env))
    return facts[protocol.state_topic("combat")]
end
start("first")
local status = step()
assert(status.phase == "positioning" and status.request_id == "first" and #casts == 0)
assert(direction and math.abs(status.x - 113) > 84, "must move away from a point-blank target")
-- 两次短暂停步后仍抵达攻击位。下一只怪不能沿用旧站位的失败计数。
for _ = 1, 39 do step() end
assert(move_state.attempts == 2 and move_state.replans == 2)
c.x = status.x
facing = c.x < 113 and "left" or "right"
status = step()
assert(status.phase == "need_facing" and direction ~= facing and direction ~= nil)
facing = direction
status = step()
assert(status.phase == "engaged" and casts[1] == 4001344 and not direction)
-- 目标消失，但不完整观测不能冒充已清场。
world.mobs, world.monsters_complete = {}, false
step()
assert(fight_state.hits == 0 and fight_state.task_id)
world.mobs, world.monsters_complete = {monster(8, c.x+5)}, true
status = step(0.4)
assert(status.phase == "positioning" and status.hits == 0 and direction)
assert(move_state.task_id == "firstmovement" and fight_state.task_id == "firstcombat")
assert(move_state.attempts == 0 and move_state.replans == 0, "a new approach needs a fresh retry budget")
for _ = 1, 19 do step() end
assert(move_state.task_id == "firstmovement" and move_state.attempts == 1)
-- 旧 Goal 的站位及过期站位都不允许继续移动。
facts[protocol.state_topic("combat")] = {goal_id = "old", phase = "positioning", x = 500, y = 100}
assert(movement.step(move_state, env) and not direction)
facts[protocol.state_topic("combat")] = nil
assert(movement.step(move_state, env) and not direction)
step(0.3)
for _, name in ipairs({"movement", "combat"}) do
    facts[protocol.control_topic(name)] = {action = "cancel", task_id = "first" .. name}
end
step()
assert(not direction and events["combat.result"].status == "cancelled" and events["movement.result"].status == "cancelled")
start("second", 4001344)
step()
step(16)
assert(events["combat.result"].reason == "attack_stalled", "a running but motionless task must terminate")
-- 两只合格目标重叠时不是死区；锁定目标和选区外的对象则不能放宽。
c.x, facing = 0, "right"
world.mobs = {monster(10, 130), monster(11, 135)}
start("crowd")
status = step()
assert(status.phase == "engaged" and casts[2] == 4001344)
world.mobs = {monster(10, 305)}
step()
assert(events["combat.result"].reason == "target_left_region" and events["combat.result"].hits == 0)
world.mobs = {monster(10, 130), monster(11, 135)}
start("lock")
facts[protocol.task_topic("combat")].mode = "area_single"
step()
assert(#casts == 2, "single mode must not shoot into ambiguous targets")
world.mobs = {monster(11, 135)}
step()
assert(not fight_state.task_id and #casts == 2, "a lost lock must not switch to a different target")
world.mobs = {monster(10, 130), monster(11, 315)}
start("outside")
step()
assert(#casts == 2, "outside targets are not interchangeable")
print("quick combat skill selection and positioning tests passed")
