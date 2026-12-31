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
local c = archer()
c.terrain.monster_spawns = { { x = 20, y = 100 } }
c:start(true)
c:advance(1500)
assert(c:read("state.json"):find("waiting_safe"))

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
