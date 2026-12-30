local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local M = {}

-- 玩家带队。首关只能从城内亲历换图；不预置题量、执行者、检查点或主控状态。
function M.city()
    local c = Client.new()
    c:allow("move", "jump", "pickup", "party", "npc_talk", "npc_reply", "drop_item")
    c.character.party = { status = "joined", id = 19, generation = 2, leader_id = 71, member_ids = { 33, 42, 71 } }
    c.scene.players = {
        { character_id = 33, name = "队友", x = 20, y = 20 },
        { character_id = 71, name = "队长", x = 545, y = 110 },
    }
    c:start()
    c:advance(500)
    c:write("config.conf", "manage_advance=0\nmanage_ap=0\nmanage_sp=0\nmanage_refuge=0\nmanage_rewards=1\n")
    c.scene.party_events = { clear = false, wrong = 0, pickups = {} }
    return c
end

function M.enter()
    local c = M.city()
    c:enter(103000800, 545, 111)
    return c
end

function M.leader()
    local c = M.city()
    c.character.party.leader_id = c.character.id
    c.character.x, c.character.y = 545, 110
    c.scene.npcs = { { template_id = 9020000, object_id = 11, x = 540, y = 110 } }
    c:command("kpq")
    assert(c:expect("party").text == "废都准备报名，请队员确认等级。")
    for _, sender in ipairs({ "外人", "队友", "队友", "队长" }) do
        assert(c:count("npc_talk") == 0)
        c.inbox = { { channel = "party", sender = sender, text = "废都等级符合要求，我准备好了。" } }
        c:advance(300)
    end
    local signup = c:expect("npc_talk")
    assert(signup.npc_id == 9020000)
    c:dispatch(signup)
    c:advance(300)
    assert(c:count("npc_talk") == 1)
    c.scene.npcs = {}
    c:enter(103000800, 545, 111)
    return c
end

function M.page(c, text)
    local talk = c:expect("npc_talk", c:count("npc_reply") + 1)
    assert(talk.npc_id == 9020001)
    c:dispatch(talk)
    local closed = c.dialog
    c.dialog = {
        dialog_open = true,
        dialog_address = "0xAA",
        npc_id = 9020001,
        lines = { text },
        buttons = { { control_id = 8193, game_x = 827, game_y = 406, width = 46, height = 18 } },
    }
    local reply = c:expect("npc_reply", c:count("npc_talk"))
    assert(reply.npc_id == 9020001 and reply.action == "next" and reply.session_id == talk.session_id)
    c:dispatch(reply)
    c.dialog = closed
    return talk.session_id
end

function M.stock(c, count, slot, ref)
    c.inventory.items =
        { { inventory_type = 4, slot = slot or 4, item_id = 4001007, quantity = count, drop_ref = ref or "first" } }
end

return M
