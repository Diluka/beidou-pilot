-- 仅替换原生观察和输入。普通 Hunt 不指定技能，由实时装备与技能资源共同决定。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local skills = require("lib.combat.skills")
local protocol = require("lib.agent.protocol")
local executor = require("lib.combat.executor")
local range = require("lib.hunt_range")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms = { { index = 1, left = -300, right = 300, segments = { -300, 300, 100, 100 } } }
local cases = {
    { job = 111, weapon = 1402004, family = "swordTL", set = 5, skill = 1001004 },
    { job = 131, weapon = 1432010, family = "spear", set = 2, skill = 1001004 },
    { job = 311, weapon = 1452012, family = "bow", set = 3, skill = 3001005, ammo = 2060000 },
    { job = 411, weapon = 1472031, family = "swordOL", set = 7, skill = 4001344, ammo = 2070015 },
}

local function setup(case)
    local c = {
        job = case.job, x = 0, y = 100, hp = 100, max_hp = 100, mp = 100,
        on_ground = true, on_rope = false, action_idle = true, skills_complete = true,
        attack_profile = { weapon_id = case.weapon, family = case.family, action_set = case.set, move_action = 4 },
        skills = { [case.skill] = { level = 10, resource = { mpCon = 10, damage = 150 } } },
    }
    local inventory = {
        status = "ok", checksums_valid = true, equipped = { { slot = -11, item_id = case.weapon } }, items = {},
    }
    if case.ammo then
        inventory.items[1] = { item_id = case.ammo, quantity = 2 }
        c.skills[case.skill].resource.bulletCount = 2
    else
        c.skills[1001005] = { level = 10, resource = { damage = 100, mpCon = 6, hpCon = 8, mobCount = 6 } }
    end
    return c, inventory
end

local function target(id, x, radius)
    return {
        object_id = id, active = true, x = x, y = 100, hp_percent = 100,
        attack_rect = { left = x - radius, right = x + radius, top = 40, bottom = 100 },
    }
end

local function hunt(c, inventory, mobs)
    local task = {
        executor = "combat", task_id = "c1", goal_id = "g1", request_id = "r1", map_id = 1,
        scene_generation = 8, hunt = true, directive_topic = "agent.combat.directive", hp_floor = 0.3,
    }
    local order = {
        version = 1, goal_id = "g1", request_id = "r1", map_id = 1, scene_generation = 8,
        combat_id = "c1", movement_id = "m1", phase = "fight", platform = 1, mode = "area_continuous",
        region_left = -250, region_right = 250, region_top = 0, region_bottom = 200,
    }
    local facts = { [protocol.task_topic("combat")] = { value = task }, [task.directive_topic] = { value = order } }
    local world = {
        map_id = 1, scene_generation = 8, character = c, inventory_info = inventory,
        ready = true, monsters_complete = true, mobs = mobs,
    }
    local state, held, casts = {}, nil, 0
    local env = { now = 0, aim = range.aim, player = {} }
    env.observe = function() return world end
    env.navigation = function() return nav end
    env.facing = function() return "right" end
    env.attack_terrain = function() return function() return true end end
    env.read = function(topic) return facts[topic] end
    env.publish = function(topic, value) facts[topic] = { value = value } end
    env.event = function() end
    env.player.skill = function(id)
        held = id
        if id then casts = casts + 1 end
        return true
    end
    return function(expected)
        env.now, casts = env.now + 0.2, 0
        assert(executor.step(state, env))
        local report = facts[protocol.state_topic("combat")].value
        assert(held == expected and casts == (expected and 1 or 0),
            ("job %d: expected %s, held %s (%s/%s)"):format(c.job, expected, held, report.phase, report.reason))
        if expected then assert(report.phase == "engaged" and report.skill_id == expected and report.hits == 0) end
        return report
    end
end

for _, case in ipairs(cases) do
    local c, inventory = setup(case)
    local loadout, reason = skills.loadout(c, inventory, {})
    assert(loadout, case.job .. ": " .. tostring(reason))
    assert(loadout.single.skill_id == case.skill)
    local mobs = { case.ammo and target(1, 160, 16) or target(1, 70, 2) }
    local step = hunt(c, inventory, mobs)
    step(case.skill)
    if case.ammo then
        local item = inventory.items[1]
        item.quantity = 1
        assert(step().reason == "projectile_ammo_unverified")
        item.item_id, item.quantity = 2061000, 200
        assert(step().reason == "projectile_ammo_unverified")
        item.item_id = case.ammo
        step(case.skill)
        if case.skill == 4001344 then
            for id, level in pairs({ [2070007] = 70, [2070018] = 70, [2070016] = 50 }) do
                item.item_id, c.level = id, level - 1
                assert(step().reason == "projectile_ammo_unverified")
                inventory.items[2] = { item_id = case.ammo, quantity = 2 }
                step(case.skill)
                inventory.items[2], c.level = nil, level
                step(case.skill)
            end
        end
    else
        assert(loadout.area.skill_id == 1001005)
        -- V17 动作表：长剑 52、枪 60 可触及全部普通动作，但分别漏掉 swingTF、swingPF。
        -- 长剑 90 仅部分变体的 swingT2 能及，枪 113 超过 stabT2。两处都不能计作稳定覆盖。
        local near = target(2, case.job == 111 and 52 or 60, 1)
        local far = target(3, case.job == 111 and 90 or 113, 1)
        for _, shot in ipairs({ loadout.single, loadout.area }) do
            assert(range.evaluate(shot, c, near, "right") == "variable")
            assert(range.evaluate(shot, c, far, "right") == "variable")
            assert(range.evaluate(shot, c, target(4, -70, 2), "left") == "inside")
        end
        mobs[2] = near
        step(case.skill)
        mobs[2] = target(2, 76, 2)
        step(1001005)
    end

    -- 换装时，旧档不能匹配新装备。无原生核实档时也不能从武器号推定可用。
    local profile = c.attack_profile
    c.attack_profile = nil
    assert(step().phase == "paused")
    c.attack_profile = profile
    for key, wrong in pairs({ family = "swordTS", action_set = 1, weapon_id = 1322005 }) do
        local saved = profile[key]
        profile[key] = wrong
        assert(not skills.loadout(c, inventory, {}), case.job .. ": " .. key)
        profile[key] = saved
    end
    inventory.checksums_valid = false
    assert(not skills.loadout(c, inventory, {}))
    inventory.checksums_valid = true
    inventory.equipped[1].item_id = case.weapon // 10000 * 10000 + 9999
    assert(not skills.loadout(c, inventory, {}))
    c.attack_profile = nil
    assert(not skills.loadout(c, inventory, {}))
    inventory.equipped[1].item_id = 1302000 -- 单手剑不在本次验证范围内。
    assert(not skills.loadout(c, inventory, {}))
end
print("ordinary Hunt physical profiles: automatic attacks, equipment and ammo checks passed")
