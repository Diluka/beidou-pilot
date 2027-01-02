local kpq = dofile(BOT_ROOT .. "/test/kpq_fixture.lua")

-- 四人队长已进首关。没有向主控下达报名命令，也没有准备回信。
for _, mode in ipairs({ "manual", "cold", "other_map", "after_check" }) do
    local c = kpq.city({ signed_in = true })
    c.character.party.leader_id = c.character.id
    table.insert(c.character.party.member_ids, 83)
    table.insert(c.scene.players, { character_id = 83, name = "同伴", x = 0, y = 110 })
    if mode == "cold" then
        c:cancel()
        c:advance(500)
    elseif mode == "other_map" then
        c:enter(100000000, 10, 100)
        c:advance(500)
    elseif mode == "after_check" then
        c.character.x, c.character.y = 545, 110
        c.scene.npcs = { { template_id = 9020000, object_id = 11, x = 540, y = 110 } }
        c:command("kpq")
        assert(c:expect("party").text:find("准备报名", 1, true))
        c.scene.npcs = {}
    end
    c:enter(103000800, -1077, 112)
    if mode == "cold" then c:start() end
    c:advance(4200)
    local worker = assert(c:session("lib.kpq.run"), mode)
    assert(worker.return_reason.bot_leader and worker.return_reason.phase == "assist", mode)
    assert(c:expect("party", mode == "after_check" and 2 or 1).text:find("自动带队", 1, true))
    c:command("stop")
    c:advance(1200)
    assert(not c:session("lib.kpq.run") and c:session(worker.id).control_released)
    c:enter(103000801, 100, 100)
    c:advance(500)
    assert(not c:session("lib.kpq.run"))
    c:enter(103000000, 545, 110)
    c:advance(500)
    c:enter(103000800, -1077, 112)
    c:advance(500)
    local next_run = assert(c:session("lib.kpq.run"), mode .. " 未重新进场 " .. c:session(c.id).status)
    assert(next_run.id ~= worker.id)
end

-- 队员已有通行证，按交接点的实物丢证，不重做领题和换证。
do
    local c = kpq.city()
    c.inventory.items = { { inventory_type = 4, item_id = 4001008, slot = 1, quantity = 1, drop_ref = "earned" } }
    c:enter(103000800, 545, 111)
    local pass = c:expect("drop_item")
    assert(pass.ref == "earned" and pass.count == 1)
    c:dispatch(pass)
    c.inventory.items = {}
    c:advance(1000)
    assert(c:session(pass.session_id).return_reason.phase == "wait_clear")
end

-- 首次观察已在机关关时以当前地图领题，不经过上一关和报名 NPC。
do
    local c = kpq.city()
    c.character.party.leader_id = c.character.id
    c:enter(103000802, 1186, -75)
    local pose = c.character.physics
    pose.x, pose.y, pose.on_ground = 1186, -75, true
    for i = 1, 8 do
        pose.update_id = i
        c:advance(60)
    end
    assert(c:expect("npc_talk").npc_id == 9020001)
end
