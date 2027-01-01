local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
-- 第一拍仅暂停执行体；确认放键前后遇到长帧，都不能让未提交的请求锁住新命令。
for _, releasing in ipairs({ false, true }) do
    local c = Client.new()
    c:manage("revive")
    c:start()
    c:advance(500)
    if releasing then
        c:allow("move")
        c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 95, y = 100 } }
        c:command("move", { move_kind = "npc", target = "拉克里斯" })
        assert(c:expect("move").keys[1] == "right")
        -- 移动刚核对过持键，1ms 后主控先看到死亡，下一帧放键尚未确认。
        c:tick(119 - c.now % 100)
    end
    c.character.hp, c.world.dead = 0, nil
    local old = c:command("revive")
    if releasing then c:tick(1) end
    c:wait(function() return (c:read("events.jsonl") or ""):find('"status":"reviving"') end)
    c:tick(3300)
    local result = c:read("queue/rejected/" .. old)
    assert(result and result:find(releasing and "release_pending" or "revive_not_confirmed"), result)
    assert(c:count("revive") == 0)
    local fresh = c:command("revive")
    c:allow("revive")
    local retry = c:expect("revive")
    assert(retry.token and not c:read("queue/done/" .. fresh))
    c:dispatch(retry)
    c.character.hp = 50
    c:advance(500)
    assert(c:read("queue/done/" .. fresh) == "ok\n" and c:count("revive") == 1)
end

-- 旧请求过期不代表已点击。只有明确未派发时，新命令才能再次申请。
for _, outcome in ipairs({ "missing", "sent", "late", "absent" }) do
    local c = Client.new()
    c:manage("revive")
    c:start()
    c:advance(500)
    c.character.hp, c.world.dead, c.world.revive_requestable = 0, nil, nil
    c:allow("revive")
    local denied = outcome == "late" or outcome == "absent"
    if denied then c.deny.revive = "revive_dialog_unavailable" end
    local old = c:command("revive")
    local first = c:expect("revive")
    if denied then
        assert(first.denied == "revive_dialog_unavailable" and not first.token)
    elseif outcome == "sent" then
        c:dispatch(first)
    end
    if outcome == "absent" then
        c:advance(3300)
    else
        c:tick(denied and 3300 or 11000)
    end
    c:wait(function() return c:read("queue/rejected/" .. old) end)
    local n = c:count("revive")
    c.deny.revive = nil
    local fresh = c:command("revive")
    if denied then
        local retry = c:expect("revive", n + 1)
        assert(retry.token and not c:read("queue/done/" .. fresh))
        c:dispatch(retry)
        c.character.hp, c.world.dead, c.world.revive_requestable = 50, false, false
        c:advance(500)
        assert(c:read("queue/done/" .. fresh) == "ok\n" and c:count("revive") == n + 1)
    else
        c:advance(500)
        assert(c:count("revive") == 1 and c:read("queue/rejected/" .. fresh):find("revive_not_confirmed"))
    end
end

for _, outcome in ipairs({ "resume", "stop", "timeout", "disabled", "revoked", "dispatched" }) do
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
    local hunt = c:command("hunt", { skill_id = 2001005 })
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
    actor.hp, c.world.dead, c.world.revive_requestable = 50, false, false
    c:enter(c.world.map_id, 10, 100)
    c:advance(1000)
    assert(c:count("revive") == (outcome == "disabled" and 0 or 1))
    local targets = c:read("targets.json")
    if outcome == "resume" then
        assert(targets:find('"request_id":"' .. hunt .. '"', 1, true), targets)
        assert(targets:find('"execution_id":"' .. c.id .. "-hunt-", 1, true), targets)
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
        local reason = outcome == "stop" and "cancelled" or "character_dead"
        assert(targets:find('"phase":"stopped"') and targets:find('"reason":"' .. reason .. '"'), targets)
    end
    if outcome ~= "timeout" and outcome ~= "disabled" and outcome ~= "revoked" then
        assert(c:read("queue/done/" .. manual) == "ok\n")
    end
end
