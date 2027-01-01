local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
for _, outcome in ipairs({ "resume", "stop", "floor", "timeout", "disabled", "revoked", "dispatched" }) do
    local c = Client.new()
    local actor = c.character
    actor.job, actor.magic_origin_is_caster = 200, true
    actor.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
    if outcome == "disabled" then
        c:manage("hunt")
    else
        c:manage("hunt", "revive", "return_trip")
    end
    c.scene.monsters_complete = false
    c:start()
    c:advance(300)
    local hunt = c:command("hunt", { hp_floor = 0.4, skill_id = 2001005 })
    c:advance(500)
    assert(c:read("queue/done/" .. hunt) == "ok\n")
    actor.hp, c.world.dead, c.world.revive_requestable = 0, true, true
    local manual = c:command("revive")
    if outcome ~= "disabled" then
        c:allow("revive")
        if outcome == "revoked" then c.deny.revive = "revive_dialog_unavailable" end
        local revive = c:expect("revive")
        assert(not c:read("queue/done/" .. manual))
        if outcome == "revoked" or outcome == "dispatched" then c:manage("hunt") end
        if outcome == "revoked" then
            assert(revive.denied == "revive_dialog_unavailable" and not revive.token)
        else
            c:feedback(revive, { dispatched = true, reason = "revive_request_dispatched" })
        end
    end
    c:advance(500)
    assert(c:read("state.json"):find('"activity":{"kind":"dead","phase":"wait"}', 1, true))
    if outcome == "stop" then
        local stop = c:command("stop")
        c:wait(function() return c:read("queue/done/" .. stop) end)
    elseif outcome == "timeout" then
        c:tick(11000)
        c:advance(300)
        assert(c:read("queue/rejected/" .. manual):find("revive_not_confirmed"))
    elseif outcome == "revoked" or outcome == "disabled" then
        assert(c:read("queue/rejected/" .. manual):find("revive_disabled"))
    end
    actor.hp, c.world.dead, c.world.revive_requestable = outcome == "floor" and 240 or 500, false, false
    c:enter(c.world.map_id, 10, 100)
    c:advance(1000)
    assert(c:count("revive") == (outcome == "disabled" and 0 or 1))
    local targets = c:read("targets.json")
    if outcome == "resume" then
        assert(targets:find('"request_id":"' .. c.id .. "-hunt-", 1, true) and targets:find('"hp_floor":0.4'), targets)
        c.world.facing, c.scene.monsters_complete = "Right", true
        c.scene.monsters = {
            {
                object_id = 1,
                template_id = 100100,
                x = 60,
                y = 100,
                active = true,
                can_fly = false,
                attack_rect = { left = 48, right = 72, top = 70, bottom = 100 },
            },
        }
        c:allow("skill")
        assert(c:expect("skill").skill_id == 2001005)
    else
        assert(targets:find('"phase":"stopped"') and targets:find('"reason":"character_dead"'), targets)
    end
    if outcome ~= "timeout" and outcome ~= "disabled" and outcome ~= "revoked" then
        assert(c:read("queue/done/" .. manual) == "ok\n")
    end
end
