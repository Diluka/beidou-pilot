local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local f = dofile(BOT_ROOT .. "/test/lpq_fixture.lua")

local function rat(id)
    return {
        object_id = id,
        template_id = 9300006,
        active = true,
        x = -75,
        y = -180,
        attack_rect = { left = -91, right = -59, top = -220, bottom = -180 },
    }
end

-- 无动作框的单手剑：已指定近身目标时才允许试挥。后摇不能中止任务或改用普攻。
do
    local c = f.first(15)
    c.scene.monsters = { rat(1) }
    local first = c:expect("skill")
    assert(first.skill_id == 1001004 and first.session_id == c.worker)
    c:dispatch(first)
    c.character.action_idle = false
    c:advance(500)
    assert(c:count("skill") == 1 and #c.held == 0)
    c.character.action_idle = true
    local second = c:expect("skill", 2)
    assert(second.skill_id == 1001004 and second.session_id == c.worker)
end

-- 已经核实过动作组的同一把剑，即使换怪也要等本拍动作框恢复。
do
    local c = f.first(15)
    local profile = { weapon_id = 1402004, action_set = 5, family = "swordTL" }
    c.inventory.equipped, c.character.attack_profile = { { slot = -11, item_id = 1402004 } }, profile
    c.scene.monsters = { rat(1) }
    c:dispatch(c:expect("skill"))
    c.character.attack_profile, c.scene.monsters = nil, { rat(2) }
    c:advance(500)
    assert(c:count("skill") == 1 and #c.held == 0)
    c.character.attack_profile = profile
    assert(c:expect("skill", 2).session_id == c.worker)
end

-- 同一单手剑不提供选场几何；手选技能也不能绕过实装校验。
do
    local c = Client.new()
    c:manage("hunt")
    f.pose(c, -120, -180)
    c.character.job, c.character.level = 110, 40
    c.character.buffs_status, c.character.buffs = "ok", {}
    c.character.skills = { ["1001004"] = { level = 1, resource = { mpCon = 4, damage = 108 } } }
    c.inventory.equipped, c.scene.monsters = { { slot = -11, item_id = 1302000 } }, { rat(1) }
    c:write("agent-condition.tsv", "1\t1\n1001004\t1\tmpCon=4\tdamage=108\n")
    c:start()
    c:advance(500)
    for _, spec in ipairs({ {}, { skill_id = 1001004 } }) do
        local id = c:command("hunt", spec)
        c:advance(600)
        assert(c:read("queue/rejected/" .. id) == "rejected=skill_range_unverified\n" and #c.held == 0)
    end
end
