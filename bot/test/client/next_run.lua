local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")

local function say(c, sender, text)
    c.inbox = { { channel = "party", sender = sender, text = text, id = "m" .. c.now, created_ms = c.now } }
    c:advance(300)
end

-- 机关给出本关开门事件；观察本端上键后才切图。领奖与两张内拉图按本端窗口逐一答复。
local function finish(c, worker)
    local players = c.scene.players
    for _, gate in ipairs({ { 716, 115 }, { -218, 100 }, { 1331, -121 }, { 1331, -121 } }) do
        c.scene.party_events.clear = true
        c.character.x, c.character.y = gate[1], gate[2]
        local pose = c.character.physics
        pose.x, pose.y, pose.on_ground, pose.update_id = gate[1], gate[2], true, c.now
        c:advance(500)
        assert(c:session(worker).return_reason.phase == "gate")
        c.scene.players = {}
        c:wait(function() return c.held[1] == "up" end, 3000)
        c.scene.players = players
        c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
        pose.x, pose.y, pose.update_id = 288, -2700, c.now
        c:enter(c.world.map_id + 1, 288, -2700)
    end
    c.scene.party_events.clear = true
    kpq.page(c, "小奖品")
    c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
    c:enter(103000805, 567, 165)
    kpq.page(c, "准备好离开这张地图", 9020002, "yes")
    c:enter(103000890, -1060, 112)
    kpq.page(c, "返回城市", 9020002)
    c:enter(103000000, 545, 110)
    c:advance(1000)
    assert(c:session(worker).return_reason == "home" and c:session(worker).control_released)
    assert(c:read("kpq.session") == "" and not c:session("lib.kpq.run") and #c.held == 0)
end

-- 玩家带队：首轮领题、换证、交给玩家。第二轮题量变化，不能继承已交、已收齐或已开门。
local function player_leads(path)
    local c = kpq.city({ signed_in = path == "same" or path == "roster" })
    c.character.x, c.character.y = 545, 110
    c:command("follow", { target = "队长" })
    c:advance(500)
    c:enter(103000800, 545, 111)
    local first = kpq.page(c, "收集与战士首次转职所需最低等级相同数量的通行证。")
    kpq.stock(c, 10)
    assert(c:expect("party").text == "证书收齐了，我继续帮忙。")
    say(c, "队友", "证书收齐了，我继续帮忙。")
    kpq.page(c, "这是正确的答案！为此，你刚刚获得了一个通行证。")
    c.inventory.items = { { inventory_type = 4, slot = 3, item_id = 4001008, quantity = 1, drop_ref = "pass" } }
    c:dispatch(c:expect("drop_item"))
    c.inventory.items = {}
    assert(c:expect("party", 2).text == "我在克鲁特旁丢下了1张通行许可证。")
    finish(c, first)
    if path == "reward" or path == "during_reward" then
        -- 另一条路径：首轮后签到到期，宿主在城内确认并续启主控，不重新组队。
        local previous = c.id
        assert(c:read("reward.request") == previous .. "\n" and c:session(previous).control_released)
        if path == "during_reward" then c:enter(103000800, 545, 111) end
        c:start({ reward_resume = { session = previous, status = "claimed" }, handoff_from = previous })
        c:advance(500)
    end
    if path ~= "during_reward" then
        assert(c:session(c.id).status == "running" and c:read("targets.json"):match('"follow":{[^}]*"target":"队长"'))
    end
    local party, players = c.character.party, c.scene.players
    if path == "roster" then
        -- 只模拟本拍投影缺失；原生名册真的失效再恢复会改变代次，见下方 generation 反例。
        c.character.party = nil
        c.scene.players, c.scene.players_complete = {}, false
    end
    -- 领奖交接时已进首关，也要按现场领新题，不能复用上局题目或重复交证。
    if path ~= "during_reward" then c:enter(103000800, 545, 111) end
    if path == "roster" then
        c:advance(500)
        assert(c:count("npc_talk") == 5 and not c:session("lib.kpq.run"))
        c.character.party = party
        c.scene.players, c.scene.players_complete = players, true
        c.character.hp = nil
        for _ = 1, 21 do
            c:tick(500)
        end
        assert(not c:session("lib.kpq.run") and c:count("npc_talk") == 5)
        c.character.hp = 600
    end
    local second = kpq.page(c, "收集与飞侠首次转职所需最低敏捷（DEX）相同数量的通行证。")
    assert(second ~= first and c:read("kpq.session") == second)
    kpq.stock(c, 8)
    assert(c:expect("party", 3).text == "我还差 17 张证书（8/25）。")
    assert(c:count("drop_item") == 1 and c:count("pickup") == 0)
end

for _, path in ipairs({ "same", "reward", "during_reward", "roster" }) do
    player_leads(path)
end

-- 名册暂缺时不能按上张地图的队伍行动；尚未领取任务也要接受停止和新目标。
for _, change in ipairs({ "leave", "leader", "generation", "stop", "follow", "scene", "dead", "disabled" }) do
    local c = kpq.city({ signed_in = true })
    local party, config = c.character.party, c:read("management.state")
    c.character.party = { status = "unknown" }
    c:enter(103000800, 545, 111)
    c:advance(500)
    assert(not c:session("lib.kpq.run"))
    local pending = change == "stop" or change == "follow"
    local worker
    if not pending then
        c.character.party = party
        worker = c:expect("npc_talk").session_id
    end
    if change == "leave" then
        c.character.party = { status = "none", generation = 3, departure = "leave" }
    elseif change == "leader" then
        c.character.party = { status = "joined", id = 19, generation = 2, leader_id = 33, member_ids = { 33, 42, 71 } }
    elseif change == "generation" then
        c.character.party = { status = "joined", id = 19, generation = 4, leader_id = 71, member_ids = { 33, 42, 71 } }
    elseif change == "stop" then
        c:command("stop")
    elseif change == "follow" then
        c:command("follow", { target = "队友" })
    elseif change == "scene" then
        c:enter(103000800, 545, 111)
    elseif change == "dead" then
        c.character.hp = 0
    else
        c:write("management.state", config:gsub("manage_quest=1\n", ""))
    end
    c:advance(500)
    c.character.party, c.character.hp = party, 600
    c:write("management.state", config)
    c:advance(1000)
    if worker and c:session(worker).status == "failed" then
        c:expect_failure(worker, change == "scene" and "unexpected_map" or "kpq_identity_changed")
    end
    assert(not c:session("lib.kpq.run") and c:count("npc_talk") == (pending and 0 or 1), change)
    if not pending then assert(c:read("state.json"):find('"phase":"stopped"'), change) end
end

-- 自己超出报名等级，无论队员还是队长，都不能发起报名；未收齐确认也不能找拉克里斯。
do
    local c = kpq.city({ signed_in = true })
    c.character.level = 31
    say(c, "队长", "废都准备报名，请队员确认等级。")
    assert(c:count("party") == 0)
    c.character.party.leader_id = c.character.id
    local id = c:command("kpq")
    c:advance(500)
    assert(c:read("queue/rejected/" .. id) == "rejected=kpq_level\n" and c:count("npc_talk") == 0)
end

local function receiving()
    local c = kpq.leader(kpq.city({ signed_in = true }))
    assert(c:expect("party", 2, 4000).text:find("自动带队", 1, true))
    local first = c:session("lib.kpq.run").id
    for _, name in ipairs({ "队友", "队长" }) do
        say(c, name, "证书收齐了，我继续帮忙。")
        say(c, name, "我已到克鲁特身边，带了1张通行许可证。")
    end
    return c, first
end

-- 只有队员最后一句丢了。即使等到重报，也不补捡，不能由其他人代报或报错数量。
local request = "请重报第91号通行许可证的交接结果。"
for _, outcome in ipairs({ "reported", "timeout", "pet" }) do
    local c, first = receiving()
    assert(c:expect("party", 4).text == "队友，请把通行许可证交给我。")
    c.scene.drops = { { object_id = 91, item_id = 4001008, landed = true, x = 545, y = 111 } }
    say(c, "队友", "通行许可证已落地，队长请捡第91号物品。")
    assert(c:expect("pickup").session_id == first)
    c.scene.drops = {}
    c.scene.party_events.pickups = { { seq = 1, character_id = 42, object_id = 91, pet = outcome == "pet" } }
    c.inventory.items = { { inventory_type = 4, slot = 3, item_id = 4001008, quantity = 1 } }
    if outcome == "pet" then
        c:advance(200)
        c:expect_failure(first, "handoff_wrong_picker")
    else
        for _ = 1, 8 do
            c:tick(500)
        end
        assert(c:count("party") == 4)
        assert(c:expect("party", 5).text == request)
        say(c, "队长", "我交的1张通行许可证，队长已捡。")
        say(c, "队友", "我交的2张通行许可证，队长已捡。")
        for _ = 1, 24 do
            c:tick(500)
        end
        assert(c:count("party") == 5)
        if outcome == "timeout" then
            for _ = 1, 60 do
                c:tick(500)
            end
            c:expect_failure(first, "handoff_unconfirmed")
        else
            say(c, "队友", "我交的1张通行许可证，队长已捡。")
            assert(c:expect("party", 6).text == "队长，请把通行许可证交给我。")
        end
    end
    assert(c:count("pickup") == 1 and c:count("npc_talk") == 1)
end

local function member(peer)
    local c = kpq.enter({ peer_id = peer })
    kpq.page(c, "收集与战士首次转职所需最低等级相同数量的通行证。")
    kpq.stock(c, 10)
    c:expect("party")
    say(c, "队友", "证书收齐了，我继续帮忙。")
    say(c, "队长", "这局废都我来自动带队，大家按题收集证书。")
    kpq.page(c, "这是正确的答案！为此，你刚刚获得了一个通行证。")
    c.inventory.items = { { inventory_type = 4, slot = 3, item_id = 4001008, quantity = 1, drop_ref = "pass" } }
    c:expect("party", 2)
    say(c, "队长", "我已到克鲁特身边，带了0张通行许可证。")
    say(c, "队友", "我已到克鲁特身边，带了1张通行许可证。")
    return c
end

-- 队长已点名本人，唯独本端漏收前序队员的确认。只点名询问一次，不以邀请代替确认。
do
    local c = member(33)
    say(c, "队友", "Bot，请把通行许可证交给我。")
    for _ = 1, 12 do
        c:tick(500)
    end
    assert(c:count("party") == 2 and c:count("drop_item") == 0)
    say(c, "队长", "Bot，请把通行许可证交给我。")
    for _ = 1, 8 do
        c:tick(500)
    end
    assert(c:count("party") == 2 and c:count("drop_item") == 0)
    assert(c:expect("party", 3).text == "队友，请重报你交的通行许可证。")
    say(c, "队长", "Bot，请把通行许可证交给我。")
    say(c, "队友", "我交的2张通行许可证，队长已捡。")
    for _ = 1, 12 do
        c:tick(500)
    end
    assert(c:count("party") == 3 and c:count("drop_item") == 0)
    say(c, "队友", "我交的1张通行许可证，队长已捡。")
    c:dispatch(c:expect("drop_item"))
    c.inventory.items = {}
    c.scene.drops = { { object_id = 92, item_id = 4001008, landed = true, x = 545, y = 111 } }
    c:expect("party", 4)
    c.scene.drops = {}
    c.scene.party_events.pickups = { { seq = 1, character_id = 71, object_id = 92, pet = false } }
    assert(c:expect("party", 5).text == "通行许可证已经由队长捡起。")
    say(c, "队友", "Bot，请重报你交的通行许可证。")
    c:advance(1000)
    assert(c:count("party") == 5 and c:count("drop_item") == 1)
end

-- 交证人只对队长询问本人已确认的物件、或后续队员点名重报，每人一次。
do
    local c = member(55)
    say(c, "队长", "Bot，请把通行许可证交给我。")
    c:dispatch(c:expect("drop_item"))
    c.inventory.items = {}
    c.scene.drops = { { object_id = 91, item_id = 4001008, landed = true, x = 545, y = 111 } }
    c:expect("party", 3)
    say(c, "队长", request)
    say(c, "队友", "Bot，请重报你交的通行许可证。")
    assert(c:count("party") == 3)
    c.scene.drops = {}
    c.scene.party_events.pickups = { { seq = 1, character_id = 71, object_id = 91, pet = false } }
    assert(c:expect("party", 4).text == "通行许可证已经由队长捡起。")
    say(c, "队友", request)
    say(c, "队友", "队长，请重报你交的通行许可证。")
    say(c, "队长", "请重报第92号通行许可证的交接结果。")
    c:advance(1000)
    assert(c:count("party") == 4)
    say(c, "队长", request)
    assert(c:expect("party", 5).text == "我交的1张通行许可证，队长已捡。")
    say(c, "队长", request)
    c:advance(1500)
    assert(c:count("party") == 5 and c:count("drop_item") == 1)
    say(c, "队友", "Bot，请重报你交的通行许可证。")
    assert(c:expect("party", 6).text == "我交的1张通行许可证，队长已捡。")
    say(c, "队友", "Bot，请重报你交的通行许可证。")
    c:advance(1500)
    assert(c:count("party") == 6 and c:count("drop_item") == 1)
end

-- 机器人队长：首轮逐人核对拾取，回城不自动报名。显式再报名后重新确认等级和队员进度。
do
    local c, first = receiving()
    for i, name in ipairs({ "队友", "队长" }) do
        assert(c:expect("party", 3 + i).text == name .. "，请把通行许可证交给我。")
        local object = 90 + i
        c.scene.drops = { { object_id = object, item_id = 4001008, landed = true, x = 545, y = 111 } }
        say(c, name, "通行许可证已落地，队长请捡第" .. object .. "号物品。")
        assert(c:expect("pickup", i).session_id == first)
        c.scene.drops = {}
        c.scene.party_events.pickups[i] = { seq = i, character_id = 42, object_id = object, pet = false }
        c.inventory.items = { { inventory_type = 4, slot = 3, item_id = 4001008, quantity = i } }
        say(c, name, "通行许可证已经由队长捡起。")
    end
    kpq.page(c, "恭喜你通过了这个关卡")
    c.inventory.items = {}
    finish(c, first)
    c.scene.npcs = { { template_id = 9020000, object_id = 11, x = 540, y = 110 } }
    c:advance(1500)
    assert(c:count("npc_talk") == 5 and c:count("party") == 5)
    c:command("kpq")
    c:expect("party", 6)
    say(c, "队友", "废都等级符合要求，我准备好了。")
    for _ = 1, 21 do
        c:tick(500)
    end
    assert(c:read("state.json"):find("kpq_member_not_ready", 1, true) and c:count("npc_talk") == 5)
    local signup = kpq.signup(c)
    assert(signup.session_id ~= first)
    local party = c.character.party
    c.world.ready = false
    c:enter(103000800, 545, 111)
    c:advance(500)
    c.character.party = nil
    c.world.ready = true
    c:advance(500)
    assert(c:session(signup.session_id).status == "running" and c:count("npc_talk") == 6)
    c.character.party = party
    assert(c:expect("party", 8, 4000).text:find("自动带队", 1, true))
    assert(c:session(signup.session_id).return_reason.phase == "assist" and c:count("pickup") == 2)
end
