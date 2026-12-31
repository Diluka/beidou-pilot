local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

-- 狩猎中的治疗需要队友上报。施法者扣蓝不能证明队友受益，上限变化也不是恢复量。
for _, case in ipairs({ { 1000, 1000, "observed" }, { 350, 1000, "unchanged" }, { 700, 1600, "unknown" } }) do
    local c = Client.new()
    c:manage("hunt", "buffs", "coordination", "metrics")
    local a = c.character
    a.job, a.level, a.magic_origin_is_caster = 231, 80, true
    a.on_rope, a.buffs_status, a.buffs = false, "ok", {}
    a.skills = {
        ["2301002"] = { level = 30, resource = { mpCon = 24, mobCount = 6 } },
        ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } },
    }
    a.party = { status = "joined", id = 80, generation = 1, member_ids = { 42, 30 }, leader_id = 42 }
    c.inventory.equipped = { { slot = -11, item_id = 1372016 } }
    c.scene.players = { { character_id = 30, name = "队友", x = 60, y = 100 } }
    c:write("agent-condition.tsv", "1\t2\n2301002\t30\tmpCon=24\n2001005\t20\tmpCon=20\tmad=40\n")
    c:start()
    c:advance(500)
    local id = c:command("hunt", { skill_id = 2001005 })
    c:wait(function() return c:read("queue/done/" .. id) end)
    assert(c:read("queue/done/" .. id) == "ok\n")
    assert(c:read("state.json"):find('"states":[]', 1, true))
    local function report(seq, hp, max_hp)
        local basis = c:read("state.json"):match('"sample_seq":(%d+)')
        local now = os.time() * 1000 + c.now % 1000
        c:write(
            "support.conf",
            ("v1 %s 42 103000000 1 80 1 %s %d\npeer 30 teammate 9 3 %d %d %d 60 100 hunt %d %d 5 50 0%s\n"):format(
                c.id,
                basis,
                now + 2400,
                seq,
                now - 100,
                now + 2400,
                hp,
                max_hp,
                seq == 90 and " pressure" or ""
            )
        )
    end
    c:allow("skill")
    report(90, 350, 1000)
    local cast = c:expect("skill")
    assert(cast.skill_id == 2301002)
    c:dispatch(cast)
    a.mp = a.mp - 24
    c:advance(400)
    local events = c:read("events.jsonl")
    assert(events:find('"status":"submitted"') and not events:find('"status":"observed"'))
    c:advance(700)
    assert(c:count("skill") == 1, "没有新上报时不能重复申请治疗")
    report(91, case[1], case[2])
    c:advance(1200)
    local data = c:read("hunt.jsonl")
    assert(data:find('"status":"' .. case[3] .. '","target":30', 1, true), data)
    assert(data:find('"hp_after":' .. case[1]) and data:find('"after_seq":91'))
    assert(c:read("events.jsonl"):find('"after_sequence":91,"attribution":"unknown"', 1, true))
    if case[3] == "unknown" then assert(c:read("events.jsonl"):find("max_hp_changed")) end
end

-- 连续两次低血且本轮净损失再发生一次就会触及停猎线，才向队友报告求助。
local c = Client.new()
c:manage("hunt", "coordination")
local a = c.character
a.party = { status = "joined", id = 80, generation = 1, member_ids = { 42, 30 }, leader_id = 42 }
a.buffs_status, a.buffs = "ok", {}
a.job, a.magic_origin_is_caster = 200, true
a.skills = { ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } } }
c:start()
c:advance(500)
c:command("hunt", { hp_floor = 0.3 })
c:advance(400)
local function pressure(hp)
    a.hp = hp
    local seq = c:read("state.json"):match('"sample_seq":(%d+)')
    local status = c:wait(function()
        local snapshot = c:read("state.json")
        return snapshot:match('"sample_seq":(%d+)') ~= seq and snapshot
    end)
    local support = assert(status:match('"support":(%b{})'))
    assert(support:find('"activity":"hunt"') and support:find('"hp":' .. hp))
    return support:find('"pressure":true', 1, true)
end
assert(not pressure(350) and not pressure(349) and pressure(240) and not pressure(241))
