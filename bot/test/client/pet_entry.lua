-- 宿主双击期间队长带队入场。下一拍就应看到本关目标，放键前不能启动第二个执行者。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local tower = dofile(BOT_ROOT .. "/test/lpq_fixture.lua")
local wake = "agent-operation.request"
local slots = { 23, 22, 24, 25, 26, 27, 28, 46, 14 }

local function goal(c, id)
    local data = c:read("state.json"):match('"goals":(%b[])')
    for row in data:gmatch("%b{}") do
        if row:find('"id":"' .. id .. '"') then return row end
    end
end

local function handoff(c)
    c:wait(function() return c:read(wake) == c.id .. "\n" end)
    local h = c:session(c.id).return_value
    assert(h.operation.kind == "pet_wear_set", h.operation.kind)
    c:write(wake, "")
    return h
end

local function resume(c, h, status, count)
    h.previous_session = c.id
    h.result = {
        ok = status == "interrupted" or status == "equipped",
        status = status,
        completed = count,
        reason = status == "unconfirmed" and "pet_wear_unconfirmed"
            or status == "rejected" and "pet_wear_rejected"
            or nil,
        cause = status == "rejected" and "pet_unavailable" or nil,
        character_id = c.character.id,
        pet_id = 5000041,
        instance = 9,
        manifest = h.operation.manifest,
        map_id = c.world.map_id,
        scene_generation = c.world.scene_generation,
    }
    c:start({ agent_maintenance = true, agent_resume = h, handoff_from = c.id })
end

for _, mode in ipairs({
    "kpq",
    "lpq",
    "stop",
    "revoked",
    "changed",
    "done",
    "stalled",
    "partial",
    "before",
    "no_quest",
    "loading",
    "retry",
}) do
    local lpq = mode == "lpq"
    local c = Client.new()
    c:write("events.jsonl", "")
    c:write(wake, "")
    c:allow("move", "jump", "party", "npc_talk")
    local a = c.character
    if lpq then
        c.world.map_id = 221024500
        a.id, a.level, a.job = 11, 40, 110
        a.party = { status = "joined", id = 19, generation = 2, leader_id = 15, member_ids = { 11, 12, 13, 14, 15 } }
    else
        a.id, a.level, a.job = 9, 27, 200
        a.party = { status = "joined", id = 19, generation = 2, leader_id = 8, member_ids = { 4, 8, 9, 13 } }
    end
    c:manage("party", "coordination", "chat", "travel", lpq and "lpq" or "quest", "hunt", "rewards", "pet", "refuge")
    local day = "return {day=%d,character_id=%d,daily='claimed',online={},minutes=0,observed_at=%d}"
    c:write("reward-state.lua", day:format((os.time() + 8 * 3600) // 86400, a.id, os.time()))
    c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
    c.ui = { status = "ok", windows = {} }
    c.world.scene_generation = 5
    a.pet_care = {
        character_id = a.id,
        generation = 5,
        active_count = 1,
        inventory_complete = true,
        pets = { { item_id = 5000041, instance = "9", slot = 1, active = true, fullness = 84 } },
        equipment = { ["23"] = 1812000 },
        hp_item = 0,
        mp_item = 0,
    }
    c.inventory.capacities, c.inventory.equipped = { ["1"] = 24, ["2"] = 24, ["4"] = 24, ["5"] = 24 }, {}
    local bag = { { inventory_type = 5, slot = 1, item_id = 5000041 } }
    c.inventory.items = bag
    for i = 2, mode == "partial" and 8 or 9 do
        bag[i] = { inventory_type = 1, slot = i, item_id = i == 9 and 1802053 or 1811999 + i }
    end
    local function wear(i)
        local item = table.remove(bag, i)
        a.pet_care.equipment[tostring(slots[item.slot])] = item.item_id
    end
    if mode == "loading" or mode == "retry" then
        wear(7)
        wear(4)
        wear(2)
    end
    c:start(true)
    local h
    if mode == "before" then
        -- 申请穿戴后、宿主领到操作前换图。落点与旧槽都不可沿用。
        c:wait(function()
            local current = c:read("state.json")
            return current and current:find('"session_id":"' .. c.id .. '"') and goal(c, "upkeep")
        end)
    else
        h = handoff(c)
    end
    if mode == "retry" then
        resume(c, h, "interrupted", 0)
        h = handoff(c)
    elseif mode ~= "loading" then
        wear(7)
        wear(4)
        wear(2)
    end
    c.terrain.monster_spawns = { { x = 500, y = 400, template_id = 9300000 } }
    -- 普通换图只更新场景代次，原生宠物快照的代次不变。
    if lpq then
        tower.enter(c, 922010100, -120, -180)
    else
        c:enter(103000800, -1077, 112)
    end
    if mode == "changed" then a.pet_care.pets[1].instance = "10" end
    if mode == "done" then
        while #bag > 1 do
            wear(2)
        end
    end
    if mode == "loading" then
        resume(c, h, "rejected")
    elseif mode == "retry" then
        resume(c, h, "interrupted", 0)
    elseif h then
        resume(c, h, "unconfirmed")
    end
    local kind = lpq and "lpq" or "kpq"
    local module = "lib." .. kind .. ".run"
    if mode == "stop" then c:command("stop") end
    if mode == "revoked" then c:manage("party", "coordination", "chat", "travel", "quest", "hunt", "rewards") end
    if mode ~= "stop" and mode ~= "revoked" and mode ~= "changed" and mode ~= "done" then
        c:wait(function()
            local current = c:read("state.json")
            return current:find('"session_id":"' .. c.id .. '"') and current:find('"map_id":' .. c.world.map_id)
        end)
        local quest = assert(goal(c, "party_quest"), c:read("state.json"))
        assert(quest:find('"blocked_by":"upkeep"') and quest:find('"state":"blocked"') and quest:find(kind), quest)
        local pending = assert(goal(c, "upkeep"))
        assert(pending:find('"state":"running"') and pending:find("pet_wear_set"), pending)
        local next_batch = handoff(c)
        assert(not c:session(module) and not next(c.held))
        local manifest = "1812002:3;1812004:5;1812005:6;1812007:8;" .. (mode == "partial" and "" or "1802053:9;")
        assert(next_batch.operation.manifest == manifest and next_batch.map_id == c.world.map_id)
        if mode == "no_quest" then c:manage("pet") end
        -- 单次零进度仍可重试；第二次按最新实物决定结果，不因未完成就重购。
        resume(c, next_batch, "interrupted", 0)
        local retry = handoff(c)
        assert(not c:session(module))
        if mode == "no_quest" then
            assert(not goal(c, "party_quest"))
        else
            assert(goal(c, "party_quest"):find('"blocked_by":"upkeep"'))
        end
        assert(retry.operation.manifest == manifest)
        if mode == "stalled" then
            resume(c, retry, "interrupted", 0)
        else
            local count = #bag - 1
            while #bag > 1 do
                wear(2)
            end
            resume(c, retry, "equipped", count)
        end
    end
    c:advance(1200)
    assert(c:read(wake) == "", mode)
    if mode == "stop" or mode == "no_quest" then
        assert(not goal(c, "party_quest") and not c:session(module) and not next(c.held))
        if mode == "no_quest" then assert(c:read("events.jsonl"):find('"status":"ready"')) end
    else
        assert(c:session(module) and goal(c, "party_quest"):find('"state":"running"'), mode)
        assert(not goal(c, "upkeep"))
        local events = c:read("events.jsonl")
        local ending = ({ changed = "pet_target_changed", stalled = "wear_interrupted", partial = "equipment_partial" })[mode]
        if mode ~= "revoked" then assert(events:find('"status":"' .. (ending or "ready") .. '"'), events) end
        c:command("stop")
        c:advance(1200)
        assert(not goal(c, "party_quest") and not c:session(module))
    end
end
