-- 同一动作组按当次资源选框。矛能用两种一转攻击，不能把形象表里其他职业的招式当成普攻。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

for _, choice in ipairs({ "auto", "single", "area", "basic" }) do
    local c = Client.new()
    c:manage("hunt")
    c:allow("skill", "attack", "move")
    c.world.facing = "Right"
    local actor = c.character
    actor.job, actor.level = 100, 22
    if choice ~= "basic" then
        actor.skills = {
            ["1001004"] = { level = 20, resource = { mpCon = 12, damage = 260 } },
            ["1001005"] = { level = 2, resource = { mpCon = 6, hpCon = 8, damage = 75, mobCount = 6, range = 130 } },
        }
    end
    local actions = { tripleSwing = { { -7, -20, -1, 0 } } }
    for _, name in ipairs({ "swingP1", "swingP2", "swingT2", "stabT1", "stabT2", "swingPF", "stabTF" }) do
        actions[name] = { { -115, -57, -34, -6 }, { -101, -58, -48, -4 } }
    end
    actor.attack_profile =
        { weapon_id = 1442007, family = "poleArm", action_set = 2, move_action = 4, actions = actions }
    c.inventory.equipped = { { slot = -11, item_id = 1442007 } }
    c.scene.monsters = {
        {
            object_id = 8,
            template_id = 100100,
            x = 75,
            y = 100,
            active = true,
            can_fly = false,
            attack_rect = { left = 63, right = 87, top = 70, bottom = 100 },
        },
    }
    c:start()
    c:advance(500)
    local menu = c:read("targets.json")
    assert(not menu:find("hunt_unavailable"), choice)
    if choice == "basic" then
        assert(menu:find('"auto_skill_id":0'))
    else
        assert(menu:find('"auto_skill_id":1001004') and menu:find('"auto_area_skill_id":1001005'))
    end
    if choice == "basic" then
        actor.attack_profile.actions, actor.attack_profile.actions_pending = nil, true
    end
    local id = c:command(
        "hunt",
        choice == "single" and { skill_id = 1001004 } or choice == "area" and { area_skill_id = 1001005 } or {}
    )
    if choice == "basic" then
        c:advance(5000)
        assert(c:count("attack") == 0 and c:read("targets.json"):find("profile_pending"))
        actor.attack_profile.actions, actor.attack_profile.actions_pending = actions, nil
    end
    local call = c:expect(choice == "basic" and "attack" or "skill")
    assert(c:read("queue/done/" .. id) == "ok\n" and call.token)
    if choice ~= "basic" then assert(call.skill_id == (choice == "area" and 1001005 or 1001004)) end
    c:dispatch(call)
    c:advance(300)
    assert(not c:read("events.jsonl"):find('"agent/combat/hit"'))
    c:command("stop")
    assert(c:expect("release").token == call.token)
end
