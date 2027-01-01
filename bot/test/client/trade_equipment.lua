local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local function gear(slot, tag, attack, pointer)
    local fp = tag:rep(32)
    local e = {
        ordinary = true,
        instance_fingerprint = fp,
        body_slots = { -11 },
        object_ref = ("eq1|mock-client|run|123|7|1|%d|%s|%s"):format(slot, fp, pointer or tag),
        requirements_known = true,
        requirements = {
            job = 4,
            level = 10,
            strength = 0,
            dexterity = 0,
            intelligence = 0,
            luck = 0,
            pop = 0,
        },
        expiration = "150842304000000000",
        attack_speed = 5,
        remaining_upgrade_slots = 7,
        upgrade_count = 0,
        strength = 0,
        dexterity = 0,
        intelligence = 0,
        luck = 0,
        max_hp = 0,
        max_mp = 0,
        weapon_attack = attack,
        magic_attack = 0,
        weapon_defense = 0,
        magic_defense = 0,
        accuracy = 0,
        avoidability = 0,
        hands = 0,
        speed = 0,
        jump = 0,
    }
    return { inventory_type = 1, slot = slot, quantity = 1, item_id = 1452000, equipment = e }
end

local function archer()
    local c = Client.new()
    c:manage("equip")
    c.world.scene_generation = 7
    local ch = c.character
    ch.id, ch.job, ch.level, ch.str, ch.dex, ch.int, ch.luk = 123, 310, 30, 30, 50, 4, 4
    c.inventory.capacities = { ["1"] = 24 }
    c.inventory.items = { gear(6, "a", 12, "abc") }
    c.inventory.equipped = { gear(-11, "1", 10) }
    return c
end

local receipt, proofs = "equipment.receipt.lua", "equipment-proofs.log"

local function waiting(c)
    c:advance(1500)
    local report = assert(c:read("state.json"):match('"maintenance":(%b{})'))
    assert(report:find('"equipment":"waiting_safe"'))
    assert(not c:read(receipt) and c:count("equip") == 0 and c:count("release") == 0 and #c.held == 0)
    assert(report:find('"equipment_candidate":1452000[,}]') and report:find('"equipment_slot":%-11[,}]'), report)
end

-- 启动后才捡到升级。战斗中先比较，停手时按背包实物和最新授权复核。
for _, change in ipairs({ "gone", "weaker", "moved", "better", "revoked" }) do
    local c = archer()
    c.inventory.items = {}
    c:start(true)
    c:advance(1500)
    c.character.attacking = true
    c.inventory.items = { gear(6, "a", 12, "abc") }
    waiting(c)

    if change == "gone" then
        c.inventory.items = {}
    elseif change == "weaker" then
        c.inventory.items = { gear(6, "b", 9) }
    elseif change == "moved" then
        c.inventory.items = { gear(8, "a", 12, "abc") }
    elseif change == "better" then
        c.inventory.items[2] = gear(8, "b", 15)
    else
        c:manage()
    end
    c.character.attacking = false
    if change == "moved" or change == "better" then
        c:allow("equip")
        local call = c:expect("equip")
        assert(call.ref == c.inventory.items[#c.inventory.items].equipment.object_ref and call.destination == -11)
    else
        c:advance(2000)
        assert(not c:read(receipt) and not c:read("state.json"):find('"equipment_candidate":1452000'))
    end
end

-- 真正的狩猎请求：战斗中拿到更好的弓，等清场后换，不取消原请求，刷新后还能出手。
do
    local c = archer()
    c:manage("hunt", "equip")
    c:allow("skill")
    c.world.facing, c.attack_terrain = "Right", true
    c.character.on_rope = false
    c.character.movement = { max_speed = 125, max_jump_height = 77 }
    c.character.attack_profile = { family = "bow", weapon_id = 1452000, action_set = 3, move_action = 4 }
    c.character.skills = { ["3001005"] = { level = 10, resource = { mpCon = 12, damage = 100, bulletCount = 2 } } }
    local bow = c.inventory.items[1]
    c.inventory.capacities["2"] = 24
    c.inventory.items = { { inventory_type = 2, slot = 1, item_id = 2060000, quantity = 500 } }
    local mob = {
        object_id = 7,
        template_id = 100100,
        x = 150,
        y = 100,
        active = true,
        can_fly = false,
        attack_rect = { left = 138, right = 162, top = 70, bottom = 100 },
    }
    local nav = c.terrain.navigation
    nav.terrain_left, nav.terrain_right, nav.walls, nav.ropes = -900, 900, {}, {}
    nav.platforms = {
        {
            index = 1,
            left = -900,
            right = 900,
            open_left = true,
            open_right = true,
            segments = { -900, 900, 100, 100 },
        },
    }
    for k in pairs(nav.candidates) do
        nav.candidates[k] = {}
    end
    c.scene.monsters = { mob }
    c:start(true)
    c:advance(500)
    local hunt = c:command("hunt")
    c:dispatch(c:expect("skill"))
    c.inventory.items[2] = bow
    c:advance(1600)
    assert(c:read("state.json"):find('"equipment_candidate":1452000') and not c:read(receipt))
    c:allow("equip")
    c.scene.monsters = {}
    local op = c:expect("equip", 1, 4000)
    assert(op.ref == bow.equipment.object_ref)
    c:dispatch(op)
    c.inventory.equipped[1], c.inventory.items[2] = gear(-11, "a", 12, "abc"), gear(6, "1", 10)
    c:wait(function() return not c:read(receipt) end)
    local shots = c:count("skill")
    mob.object_id = 8
    c.scene.monsters = { mob }
    c:expect("skill", shots + 1, 4000)
    assert(c:count("equip") == 1 and c:read("targets.json"):find('"request_id":"' .. hunt .. '"'))
end

-- 刷点所在的地面不能换；本人站稳在独立高台后，下层仍有怪也能换。
local c = archer()
local nav = c.terrain.navigation
nav.platforms = {
    { index = 1, left = 0, right = 300, segments = { 0, 300, 100, 100 }, open_left = true, open_right = true },
    { index = 2, left = 100, right = 200, segments = { 100, 200, 40, 40 }, open_left = true, open_right = true },
}
nav.ropes, nav.walls = {}, {}
nav.candidates = { walk = {}, step = {}, drop = {}, jumpup = { 1, 2, 150, 150, 60 }, rope = {} }
c.terrain.monster_spawns = { { x = 20, y = 100 } }
c:start(true)
waiting(c)
c.scene.monsters = { { object_id = 7, x = 20, y = 100, active = true } }
c.character.x, c.character.y, c.character.action_idle = 150, 40, false
waiting(c)
c.character.action_idle = true
c:allow("equip")
assert(c:expect("equip").ref == c.inventory.items[1].equipment.object_ref)

c = archer()
c.character.attacking = true
c:start(true)
c:advance(1200)
c.character.attacking = false
c.shop = { open = true }
c:advance(1200)
c.shop.open = false
c.scene.monsters = { { object_id = 7, x = 20, y = 100, active = true } }
c:advance(1200)
c.scene.monsters = {}
c.character.on_ground, c.character.on_rope = false, true
c:advance(1200)
c.character.on_ground, c.character.on_rope = true, false
-- 已落地停手也要等原版背包门禁明确放行。
c.character.drop_gate_open = false
waiting(c)
c.character.drop_gate_open = nil
waiting(c)
c.character.drop_gate_open = true
c:allow("equip")
local equip = c:expect("equip")
assert(equip.ref == c.inventory.items[1].equipment.object_ref and equip.destination == -11)
local pending = assert(c:read(receipt))
assert(pending:find(equip.ref, 1, true))
c:dispatch(equip)
-- 同指纹不同对象、或原件还在背包里，均不足以确认。
c.inventory.equipped = { gear(-11, "a", 12, "def") }
c.inventory.items = { gear(6, "1", 10) }
c:advance(200)
assert(c:read(receipt) == pending and not c:read(proofs))
c.inventory.equipped = { gear(-11, "a", 12, "abc") }
c.inventory.items = { gear(6, "a", 12, "abc") }
c:advance(200)
assert(c:read(receipt) == pending and not c:read(proofs))
c.inventory.items = { gear(6, "1", 10) }
c:wait(function() return not c:read(receipt) end)
assert(c:read(proofs) == "1 123 " .. ("1"):rep(32) .. " -11 " .. ("a"):rep(32) .. "\n")
assert(c:count("equip") == 1 and c:expect("release").token == equip.token)

for _, outcome in ipairs({ "timeout", "rejected", "enhanced", "broken_ledger" }) do
    c = archer()
    if outcome == "broken_ledger" then
        c:write(proofs, "sold 1-")
        c:start(true)
        c:advance(1500)
        assert(c:session(c.id).status == "running" and not c:read(receipt) and c:count("equip") == 0)
    else
        if outcome == "enhanced" then c.inventory.equipped[1].equipment.upgrade_count = 1 end
        c:allow("equip")
        c:start(true)
        local call = c:expect("equip")
        if outcome == "rejected" then
            c:reject(call, "input_busy")
        else
            c:dispatch(call)
            if outcome == "timeout" then
                c.inventory.checksums_valid = false
                c:advance(2500)
                assert(c:read(receipt) and not c:read(proofs))
                c.inventory.checksums_valid = true
            end
            c.inventory.items = { gear(6, "1", 10) }
            if outcome == "enhanced" then c.inventory.items[1].equipment.upgrade_count = 1 end
            c.inventory.equipped = { gear(-11, "a", 12, "abc") }
        end
        c:wait(function() return not c:read(receipt) end)
        assert(c:count("equip") == 1 and c:expect("release").token == call.token)
        assert((c:read(proofs) ~= nil) == (outcome == "timeout"))
    end
end
