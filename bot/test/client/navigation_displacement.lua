local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

-- 二段跳由移动起跳、战斗提交技能。起跳受击则放弃，不能向过期的起跳点补交技能。
for _, hurt in ipairs({ false, true }) do
    local c = Client.new()
    c:manage("hunt")
    local a, nav = c.character, c.terrain.navigation
    nav.platforms = {
        { index = 1, left = 0, right = 1200, open_left = false, open_right = false, segments = { 0, 1200, 100, 100 } },
    }
    nav.terrain_right, nav.walls, nav.ropes = 1200, {}, {}
    for kind in pairs(nav.candidates) do
        nav.candidates[kind] = {}
    end
    c.world.facing = "Right"
    a.job, a.level, a.x, a.on_rope, a.buffs_status, a.buffs = 411, 90, 100, false, "ok", {}
    a.skills["4111006"] = { level = 20, resource = { mpCon = 13 } }
    a.movement = {
        model = "v17_normal_continuous_v1",
        max_speed = 125,
        max_jump_height = 77,
        effective_speed = 100,
        effective_jump = 100,
    }
    c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "目标", x = 700, y = 100 } }
    c:allow("move", "jump")
    c:start()
    c:advance(500)
    c:command("move", { move_kind = "npc", target = "目标", avoid_damage = 1 })
    assert(c:expect("move").keys[1] == "right")
    c:advance(200)
    a.x = 140
    c:dispatch(c:expect("jump"))
    a.x, a.y, a.on_ground = 165, 46, false
    if hurt then
        a.hp = a.hp - 1
    else
        c:allow("skill")
        local skill = c:expect("skill")
        assert(skill.skill_id == 4111006)
        c:dispatch(skill)
    end
    c:advance(300)
    assert(c:count("skill") == (hurt and 0 or 1))
end
