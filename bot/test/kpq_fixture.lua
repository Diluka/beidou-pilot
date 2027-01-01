local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local M = {}

-- 玩家带队。首关只能从城内亲历换图；不预置题量、执行者、检查点或主控状态。
function M.city(opts)
    opts = opts or {}
    local c = Client.new()
    c:allow("move", "jump", "pickup", "party", "npc_talk", "npc_reply", "drop_item")
    c.character.id = opts.actor_id or c.character.id
    local peer = opts.peer_id or 33
    local leader = opts.leader_id or 71
    local ids = { peer, c.character.id, leader }
    table.sort(ids)
    c.character.party = { status = "joined", id = 19, generation = 2, leader_id = leader, member_ids = ids }
    c.scene.players = {
        { character_id = peer, name = "队友", x = 20, y = 20 },
        { character_id = leader, name = "队长", x = 545, y = 110 },
    }
    if opts.condition then c:write("agent-condition.tsv", opts.condition) end
    if opts.signed_in then
        -- 已签到，在线奖励尚未到期；回城后仍由同一主控收件。
        local history = "return {day=%d,character_id=%d,daily='claimed',online={},minutes=0,observed_at=%d}"
        c:write("reward-state.lua", history:format((os.time() + 8 * 3600) // 86400, c.character.id, os.time()))
    end
    c:start(opts.maintenance)
    c:advance(500)
    c:manage("party", "coordination", "chat", "quest", "rewards", "travel", "hunt", "restock")
    c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
    return c
end

function M.enter(opts)
    local c = M.city(opts)
    c:enter(103000800, 545, 111)
    return c
end

function M.signup(c)
    c.character.party.leader_id = c.character.id
    c.character.x, c.character.y = 545, 110
    c.scene.npcs = { { template_id = 9020000, object_id = 11, x = 540, y = 110 } }
    local talks, messages = c:count("npc_talk"), c:count("party")
    c:command("kpq")
    assert(c:expect("party", messages + 1).text == "废都准备报名，请队员确认等级。")
    for _, sender in ipairs({ "外人", "队友", "队友", "队长" }) do
        assert(c:count("npc_talk") == talks)
        c.inbox = { { channel = "party", sender = sender, text = "废都等级符合要求，我准备好了。" } }
        c:advance(300)
    end
    local signup = c:expect("npc_talk", talks + 1)
    assert(signup.npc_id == 9020000)
    c:dispatch(signup)
    c:advance(300)
    assert(c:count("npc_talk") == talks + 1)
    c.signups = (c.signups or 0) + 1
    c.scene.npcs = {}
    return signup
end

function M.leader(c)
    c = c or M.city()
    M.signup(c)
    c:enter(103000800, 545, 111)
    return c
end

function M.page(c, text, npc, action)
    npc, action = npc or 9020001, action or "next"
    local index = c:count("npc_reply") + 1
    -- 成功报名直接换图，没有答复动作。
    local talk = c:expect("npc_talk", index + (c.signups or 0))
    assert(talk.npc_id == npc)
    c:dispatch(talk)
    local closed = c.dialog
    c.dialog = {
        dialog_open = true,
        dialog_address = "0xAA",
        npc_id = npc,
        lines = { text },
        buttons = {
            { control_id = action == "yes" and 6 or 8193, game_x = 827, game_y = 406, width = 46, height = 18 },
        },
    }
    local reply = c:expect("npc_reply", index)
    assert(reply.npc_id == npc and reply.action == action and reply.session_id == talk.session_id)
    c:dispatch(reply)
    c.dialog = closed
    return talk.session_id
end

function M.stock(c, count, slot, ref)
    c.inventory.items =
        { { inventory_type = 4, slot = slot or 4, item_id = 4001007, quantity = count, drop_ref = ref or "first" } }
end

return M
