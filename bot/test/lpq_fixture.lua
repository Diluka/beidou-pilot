local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local M = {}
local check = "时空裂缝准备报名，请队员确认等级和分工。"
local duties = {
    [11] = "物理攻击",
    [12] = "瞬移法师",
    [13] = "隐身飞侠",
    [14] = "远程弓手",
    [15] = "物理攻击",
}

function M.say(c, id, text)
    table.insert(c.inbox, { channel = "party", sender = "玩家" .. id, text = text, party_generation = 2 })
end

function M.sent(c, text)
    c:wait(function()
        for _, call in ipairs(c.calls.party or {}) do
            if call.text == text then return true end
        end
    end, 6000)
end

function M.pose(c, x, y, fh)
    local a, pose = c.character, c.character.physics
    a.x, a.y, a.on_ground, a.on_rope = x, y, true, false
    pose.x, pose.y, pose.on_ground = x, y, true
    pose.support_foothold_id, pose.update_id = fh or 1, (pose.update_id or 0) + 1
end

function M.stand(c, x, y, fh)
    for _ = 1, 4 do
        M.pose(c, x, y, fh)
        c:advance(80)
    end
end

local function party(c, x, y)
    c.scene.players = {}
    for _, id in ipairs(c.character.party.member_ids) do
        if id ~= c.character.id then
            table.insert(c.scene.players, { character_id = id, name = "玩家" .. id, x = x, y = y })
        end
    end
end

-- 这里只合成集合点、打怪处的水平地面，换层和换图由外部物理观察提供。
local function scene(c, x, y, ...)
    local nav = c.terrain.navigation
    nav.terrain_left, nav.terrain_right = -350, 850
    nav.walls, nav.ropes, nav.platforms = {}, {}, {}
    nav.candidates = { walk = {}, step = {}, jumpup = {}, drop = {}, rope = {} }
    for i, h in ipairs({ y, ... }) do
        nav.platforms[i] =
            { index = i, left = -350, right = 850, open_left = true, open_right = true, segments = { -350, 850, h, h } }
    end
    c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
    party(c, x, y)
    M.pose(c, x, y)
end

function M.enter(c, map, x, y, ...)
    scene(c, x, y, ...)
    c:enter(map, x, y)
end

function M.tickets(c, n, item)
    c.inventory.items =
        { { inventory_type = 4, slot = 3, item_id = item or 4001022, quantity = n, drop_ref = "stack" } }
end

function M.talk(c, npc)
    c.talks = c.talks + 1
    local call = c:expect("npc_talk", c.talks, 5000)
    assert(call.npc_id == npc and call.session_id == c.worker)
    c:dispatch(call)
end

function M.page(c, npc, text)
    M.talk(c, npc)
    local closed = c.dialog
    c.dialog = {
        dialog_open = true,
        dialog_address = "0xAA",
        npc_id = npc,
        focused_talk_dialog_open = true,
        focused_window = { address = "0xAA", type_name = "CUITalk" },
        lines = { text },
        buttons = { { control_id = 1, game_x = 455, game_y = 333, width = 44, height = 17 } },
    }
    local reply = c:expect("npc_reply", c:count("npc_reply") + 1)
    assert(reply.npc_id == npc and reply.action == "next" and reply.session_id == c.worker)
    c:dispatch(reply)
    c.dialog = closed
end

function M.start(id, map, x, y, ...)
    local c = Client.new()
    c:allow("move", "jump", "pickup", "party", "npc_talk", "npc_reply", "drop_item", "skill")
    c.world.map_id, c.world.facing, c.talks = map, "Right", 0
    local a = c.character
    a.id, a.name, a.level, a.job = id, "玩家" .. id, 40, 110
    a.buffs_status, a.buffs = "ok", {}
    a.skills = { ["1001004"] = { level = 1, resource = { mpCon = 4, damage = 108 } } }
    c.inventory.equipped = { { slot = -11, item_id = 1302000 } }
    c:write("agent-condition.tsv", "1\t1\n1001004\t1\tmpCon=4\tdamage=108\n")
    a.party = { status = "joined", id = 19, generation = 2, leader_id = 15, member_ids = { 11, 12, 13, 14, 15 } }
    scene(c, x, y, ...)
    c.shop = { open = false }
    local history = "return {day=%d,character_id=%d,daily='claimed',online={},minutes=0,observed_at=%d}"
    c:write("reward-state.lua", history:format((os.time() + 8 * 3600) // 86400, id, os.time()))
    c:start(true)
    c:manage("party", "coordination", "chat", "travel", "lpq", "hunt", "rewards")
    c:advance(500)
    return c
end

function M.lobby(id) return M.start(id, 221024500, 189, 1670) end

function M.signup(id)
    local c = M.lobby(id)
    if id == 15 then
        c:command("lpq")
        assert(c:expect("party").text == check)
        for _, peer in ipairs({ 11, 12, 13, 11, 14 }) do
            assert(c:count("npc_talk") == 0)
            M.say(c, peer, "时空裂缝准备就绪，我是" .. duties[peer] .. "。")
            c:advance(200)
        end
        M.stand(c, 189, 1670)
        c.worker = assert(c:session("lib.lpq.run")).id
    else
        M.say(c, 15, check)
        assert(c:expect("party").text == "时空裂缝准备就绪，我是物理攻击。")
        assert(c:count("npc_talk") == 0)
    end
    return c
end

function M.first(id, late_leader)
    local c = M.signup(id)
    if id == 15 then M.talk(c, 2040034) end
    M.enter(c, 922010100, -120, -180)
    M.sent(c, "时空裂缝首关报到，我是物理攻击。")
    c.worker = c.worker or assert(c:session("lib.lpq.run")).id
    for peer = 11, 15 do
        if peer ~= id then
            if peer == 15 and late_leader then
                M.sent(c, "时空裂缝首关，请补报分工。")
                assert(c:session(c.worker).return_reason.phase == "formation")
            end
            M.say(c, peer, "时空裂缝首关报到，我是" .. duties[peer] .. "。")
        end
    end
    return c
end

return M
