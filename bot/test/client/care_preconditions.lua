local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")

-- 目标路线只决定转职和 SP。实际为法师，既不能沿战士路线加点，也不能代替 AP 授权。
for _, route in ipairs({ "target_job=112\n", "", "target_job=invalid\n" }) do
    local c = Client.new()
    local actor = c.character
    actor.job, actor.ap, actor.sp = 200, 5, 1
    actor.str, actor.dex, actor.int, actor.luk = 4, 4, 100, 10
    local settings = "manage_advance=1\nmanage_sp=1\n" .. route
    c:write("management.state", settings)
    c:start()
    c:advance(1000)
    c:allow("auto_ap")
    c:write("management.state", settings .. "manage_ap=1\n")
    c:dispatch(c:expect("auto_ap"))
    actor.ap, actor.int = 0, 105
    c:advance(1200)
    assert(c:count("auto_ap") == 1 and not c:read("growth-ap.receipt.lua") and not c:read("advance.request"))
    assert(c:read("state.json"):find(route == "target_job=112\n" and "job_route_mismatch" or "target_job_"))
end

-- 缺路线也不能让新角色借用原授权，或向未支持的职业派发自动加点。
do
    local c = Client.new()
    local actor = c.character
    actor.job, actor.ap = 1000, 5
    actor.str, actor.dex, actor.int, actor.luk = 4, 4, 100, 10
    c:manage("ap", "sp")
    c:start()
    c:advance(1000)
    actor.job, actor.id = 200, actor.id + 1
    c:advance(1200)
    assert(c:count("auto_ap") == 0 and not c:read("growth-ap.receipt.lua"))
end

-- 队员只需核实发问者是同城队长，不以路人的可见性决定是否答复。
do
    local c = dofile(BOT_ROOT .. "/test/kpq_fixture.lua").city({ signed_in = true })
    c.scene.players_complete = false
    local leader = c.scene.players[2]
    local function ask(sender)
        c.inbox = { { channel = "party", sender = sender, text = "废都准备报名，请队员确认等级。" } }
        c:advance(300)
    end
    c.scene.players = {}
    ask(leader.name)
    c.scene.players = { leader }
    ask("队友")
    assert(c:count("party") == 0)
    ask(leader.name)
    assert(c:count("party") == 1 and c.calls.party[1].text == "废都等级符合要求，我准备好了。")
end

-- 技能目录缺失或技能表缺读时，已学魔力精神仍与魔攻药冲突，不影响无冲突的防御药。
for _, complete in ipairs({ true, false }) do
    local c = Client.new()
    c:manage("buffs", "buff_items")
    local actor = c.character
    actor.job, actor.level = 210, 40
    actor.skills_complete, actor.skills = complete, { ["2101001"] = { level = 10 } }
    actor.buffs_status, actor.buffs = "ok", { { stat = "WDEF", value = 40 } }
    if not complete then c:write("agent-condition.tsv", "1\t1\n2101001\t10\tmad=20\tmpCon=12\ttime=600\n") end
    c.inventory.items = {
        { inventory_type = 2, slot = 1, item_id = 2002003, quantity = 2 },
        { inventory_type = 2, slot = 2, item_id = 2002011, quantity = 2 },
    }
    c:start()
    c:advance(1000)
    c:allow("use_item")
    actor.buffs = {}
    local drug = c:expect("use_item")
    assert(drug.item_id == 2002011)
    c:dispatch(drug)
    c.inventory.items[2].quantity, actor.buffs = 1, { { stat = "WDEF", value = 30 } }
    c:advance(1200)
    assert(c:count("use_item") == 1 and c:read("events.jsonl"):find('"status":"confirmed"'))
end
