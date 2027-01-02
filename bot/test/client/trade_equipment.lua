local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local function gear(slot, tag, attack, pointer, generation)
    local fp = tag:rep(32)
    local e = {
        ordinary = true,
        instance_fingerprint = fp,
        body_slots = { -11 },
        object_ref = ("eq1|mock-client|run|123|%d|1|%d|%s|%s"):format(generation or 7, slot, fp, pointer or tag),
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

-- 真正的狩猎请求：战斗中拿到更好的弓，清场或赶路途中换，不取消原请求。
for _, scenario in ipairs({ "clear", "travel", "closed", "missing", "threat", "jump", "revive" }) do
    local travel = scenario ~= "clear" and scenario ~= "revive"
    local road = scenario == "jump" and 350 or -150
    local c = archer()
    if scenario == "revive" then
        c:manage("hunt", "equip", "revive", "return_trip")
        c:allow("revive")
    else
        c:manage("hunt", "equip")
    end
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
    if travel then
        c:allow("move")
        nav.platforms[2] = {
            index = 2,
            left = 0,
            right = 900,
            open_left = true,
            open_right = true,
            segments = { 0, 900, road, road },
        }
        c.terrain.portals = {
            {
                index = 1,
                name = "stairs",
                type = 2,
                x = 280,
                y = 99,
                target_map_id = c.world.map_id,
                target_name = "road",
            },
            { index = 2, name = "road", type = 1, x = 150, y = road - 1, target_map_id = 999999999, target_name = "" },
        }
    end
    c.scene.monsters = { mob }
    c:start(true)
    c:advance(500)
    local hunt = c:command("hunt")
    c:dispatch(c:expect("skill"))
    c.inventory.items[2] = bow
    c:advance(1600)
    assert(c:read("state.json"):find('"equipment_candidate":1452000') and not c:read(receipt))
    if travel then
        -- 动作空闲、背包放行也不能抢行走键。按门后已经放键，但还没有落到出口。
        mob.object_id, mob.x, mob.y = 8, 800, road
        mob.attack_rect = { left = 788, right = 812, top = road - 30, bottom = road }
        if scenario == "jump" then
            c:allow("jump")
            c:dispatch(c:expect("jump"))
            c.character.on_ground = false
            c:advance(300)
            assert(not c:read(receipt) and c:count("equip") == 0)
            goto continue
        end
        c:wait(function() return c.held[1] == "right" end)
        for x = 20, 260, 10 do
            c.character.x = x
            c:advance(80)
            assert(c.held[1] == "right" and not c:read(receipt))
        end
        c.character.x = 280
        c:wait(function() return c.held[1] == "up" end)
        c:wait(function() return #c.held == 0 end)
        c:advance(300)
        assert(not c:read(receipt))
        c.character.x, c.character.y = 150, road
        if scenario == "closed" then
            c.character.drop_gate_open = false
        elseif scenario == "missing" then
            c.character.drop_gate_open = nil
        elseif scenario == "threat" then
            c.scene.monsters[2] = {
                object_id = 9,
                template_id = 100100,
                active = true,
                can_fly = false,
                x = 225,
                y = -150,
                attack_rect = { left = 213, right = 237, top = -180, bottom = -150 },
            }
        end
        -- 让主控看见移动执行体完成过门、尚未开始下段平走的自然交接拍。
        local shots = c:count("skill")
        c:tick(100)
        if scenario ~= "travel" then
            c:tick(100)
            c:advance(400)
            assert(not c:read(receipt) and c:count("equip") == 0)
            assert(c.held[1] == "right" or c:count("skill") > shots)
            goto continue
        end
    else
        c.scene.monsters = {}
    end
    c:allow("equip")
    if travel then c:tick(100) end
    local op = c:expect("equip", 1, 4000)
    assert(op.ref == bow.equipment.object_ref)
    c:dispatch(op)
    if scenario == "revive" then
        -- 换装已派发，原场景内死亡、复活。迟到的实装仍须凭本次对象核销。
        local pending = assert(c:read(receipt))
        c.character.hp, c.world.dead, c.world.revive_requestable = 0, true, true
        c:dispatch(c:expect("revive", 1, 4000))
        c:advance(500)
        c.character.hp, c.world.dead, c.world.revive_requestable = 500, false, false
        -- 复活后背包仍显示旧实装，超过换装确认窗口也不能再发一笔。
        c:advance(2500)
        assert(c:count("revive") == 1 and c:count("equip") == 1)
        assert(c:read(receipt) == pending and not c:read(proofs))
        -- 目标槽出现同指纹的另一把弓，仍不能核销死亡前那笔换装。
        c.inventory.equipped[1], c.inventory.items[2] = gear(-11, "a", 12, "def"), gear(6, "1", 10)
        c:advance(500)
        assert(c:read(receipt) == pending and not c:read(proofs))
    end
    c.inventory.equipped[1], c.inventory.items[2] = gear(-11, "a", 12, "abc"), gear(6, "1", 10)
    c:wait(function() return not c:read(receipt) end)
    if scenario == "revive" then
        assert(c:read(proofs) == "1 123 " .. ("1"):rep(32) .. " -11 " .. ("a"):rep(32) .. "\n")
    end
    local shots = c:count("skill")
    if travel then
        c:wait(function() return c.held[1] == "right" end)
        c.character.x = 660
    end
    mob.object_id = 8
    c.scene.monsters = { mob }
    c:expect("skill", shots + 1, 4000)
    local targets = c:read("targets.json")
    assert(c:count("equip") == 1 and targets:find('"request_id":"' .. hunt .. '"'))
    if scenario == "revive" then assert(targets:find('"execution_id":"' .. c.id .. "-hunt-", 1, true)) end
    ::continue::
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

-- 同一件升级、同一张图，动作始终空闲。上次落点不安全不能让后续盘点永久跳过现场复核。
c = archer()
c.scene.monsters = { { object_id = 7, x = 20, y = 100, active = true } }
c:start(true)
waiting(c)
assert(c:read("state.json"):find('"equipment_reason":"unsafe_position"'))
c.scene.monsters = {}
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
-- 同指纹不同对象不是要求穿戴的实例。目标出现后，原槽观察滞后不影响成功。
c.inventory.equipped = { gear(-11, "a", 12, "def") }
c.inventory.items = { gear(6, "1", 10) }
c:advance(200)
assert(c:read(receipt) == pending and not c:read(proofs))
c.inventory.equipped = { gear(-11, "a", 12, "abc") }
c.inventory.items = { gear(6, "a", 12, "abc") }
c:wait(function() return not c:read(receipt) end)
assert(c:read("events.jsonl"):find("equipment_confirmed") and not c:read(proofs))

-- 换图后同一装备实例仍在目标槽，不能因场景代次不同把已完成的换装判成未知。
c = archer()
c:allow("equip")
c:start(true)
local moved = c:expect("equip")
c:dispatch(moved)
c.world.scene_generation = 8
c.inventory.equipped = { gear(-11, "a", 12, "abc", 8) }
c.inventory.items = { gear(6, "1", 10, "1", 8) }
c:advance(200)
assert(not c:read(receipt) and c:read("events.jsonl"):find("equipment_confirmed"))

-- 背包暂时不能盘点也可以确认身上的目标，不为尚未看到的换下物签发出售证明。
c = archer()
c:allow("equip")
c:start(true)
c:dispatch(c:expect("equip"))
c.inventory.items, c.inventory.unavailable = {}, { "items" }
c.inventory.equipped = { gear(-11, "a", 12, "abc") }
c:wait(function() return not c:read(receipt) end)
assert(c:read("events.jsonl"):find("equipment_confirmed") and not c:read(proofs))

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
