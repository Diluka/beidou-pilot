-- 登录时只穿了磁铁。取购按权限进行，回图后按实物逐项续穿、绑药，不重开商城。
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local wake = "agent-operation.request"

local function handoff(c, kind, timeout)
    c:wait(function() return c:read(wake) == c.id .. "\n" end, timeout)
    local h = c:session(c.id).return_value
    assert(h.operation.kind == kind, h.operation.kind)
    c:write(wake, "")
    h.previous_session = c.id
    return h
end

local function resume(c, h, result)
    result.character_id, result.pet_id, result.instance = c.character.id, 5000041, 4
    result.map_id, result.scene_generation = c.world.map_id, c.world.scene_generation
    h.result = result
    c:start({ agent_maintenance = true, agent_resume = h, handoff_from = c.id })
end

for _, mode in ipairs({
    "buy",
    "pet_buy",
    "cash",
    "rejected",
    "unconfirmed",
    "disabled",
    "follow",
    "stop",
    "following",
    "summon",
    "window",
    "stop_pending",
}) do
    local c = Client.new()
    c:write("events.jsonl", "")
    if mode == "disabled" then
        c:manage("pet_buy", "cash", "potions")
    elseif mode == "buy" then
        c:manage("pet", "pet_buy", "cash", "potions")
    elseif mode == "pet_buy" or mode == "cash" then
        c:manage("pet", mode, "potions")
    else
        c:manage("pet", "party")
    end
    c.ui = { status = "ok", windows = {} }
    c.character.mesos, c.character.mesos_checksum_valid = 1000, true
    local pet = {
        character_id = c.character.id,
        generation = 6,
        active_count = 1,
        inventory_complete = true,
        pets = { { item_id = 5000041, instance = "4", slot = 1, active = true, fullness = 100 } },
        equipment = mode == "pet_buy" and {} or { ["23"] = 1812000 },
        hp_item = 0,
        mp_item = 0,
    }
    c.character.pet_care = pet
    c.inventory.capacities, c.inventory.equipped = { ["1"] = 24, ["2"] = 24, ["4"] = 24, ["5"] = 24 }, {}
    local bag = {
        { inventory_type = 5, slot = 1, item_id = 5000041 },
        { inventory_type = 2, slot = 3, item_id = 2000016, quantity = 10 },
        { inventory_type = 2, slot = 4, item_id = 2000018, quantity = 10 },
    }
    c.inventory.items = bag
    c:write("agent-supply.tsv", "2\t2120000\t2\t0\n2000016\t100\t0\t300\t0\t0\t0\n2000018\t100\t0\t0\t300\t0\t0\n")
    c.scene.players = { { character_id = 7, name = "Alice", x = c.character.x, y = c.character.y } }
    if mode == "summon" then
        pet.active_count, pet.pets[1].active = 0, false
    end
    if mode == "window" then bag[4] = { inventory_type = 1, slot = 9, item_id = 1812002, quantity = 1 } end
    c:start(true)
    if mode == "following" or mode == "summon" or mode == "stop_pending" then
        c:command("follow", { target = "Alice" })
        if mode == "summon" then
            local summon = handoff(c, "pet_summon")
            pet.active_count, pet.pets[1].active = 1, true
            resume(c, summon, { ok = true, status = "active" })
        end
        c:advance(600)
        assert(c:read("events.jsonl"):find('"type":"agent/follow"'))
        if mode == "stop_pending" then c:command("stop") end
    elseif mode == "window" then
        local first = handoff(c, "pet_wear_set")
        resume(c, first, { ok = false, status = "rejected", reason = "pet_wear_rejected", cause = "window_changed" })
        local wear = handoff(c, "pet_wear_set", 11000)
        bag[4], pet.equipment["24"] = nil, 1812002
        resume(c, wear, { ok = true, status = "equipped", manifest = wear.operation.manifest, completed = 1 })
    end
    if mode ~= "disabled" and mode ~= "stop_pending" then
        local fill = handoff(c, "pet_fill", 11000)
        local op, job = fill.operation, fill.resume
        assert(op.buy == (mode == "buy" and 1 or 0) and op.instance == 4 and op.pet_id == 5000041)
        assert(job.kind == "pet" and job.purchase and job.startup.phase == "pet_fill")
        assert(job.startup.resume_only and job.startup.instance == "4" and job.startup.manifest == op.manifest)
        assert(
            op.manifest
                == "5000041:60000042:0;1812000:60100000:0;1812001:60100004:0;1812002:60100036:0;"
                    .. "1812003:60100038:0;1812004:60100041:0;1812005:60100042:0;1812006:60100040:0;"
                    .. "1812007:60100064:0;1802053:60100057:0;"
        )
        if mode == "unconfirmed" or mode == "rejected" then
            resume(c, fill, { ok = false, status = mode, reason = "pet_purchase_" .. mode })
        elseif mode == "following" or mode == "summon" or mode == "window" then
            pet.generation, c.world.scene_generation = 8, 3
            resume(c, fill, { ok = true, status = "partial", withdrawn = 0, purchased = 0, spent = 0 })
        elseif mode == "follow" or mode == "stop" then
            -- 回图同拍来的指令应替换后续计划，不能抹去已经发生的取件。
            pet.generation, c.world.scene_generation = 8, 3
            bag[4] = { inventory_type = 1, slot = 9, item_id = 1812002, quantity = 1 }
            resume(c, fill, { ok = true, status = "partial", withdrawn = 1, purchased = 0, spent = 0 })
            c:command(mode, mode == "follow" and { target = "Alice" } or nil)
            c:advance(600)
            local events = c:read("events.jsonl")
            local _, count = events:gsub('"type":"agent/pet_fill"', "")
            assert(count == 1 and events:find('"withdrawn":1'), events)
            if mode == "follow" then
                bag[4].slot = 6
                local wear = handoff(c, "pet_wear_set", 11000)
                assert(wear.resume.upkeep and wear.operation.manifest == "1812002:6;")
                bag[4], pet.equipment["24"] = nil, 1812002
                resume(c, wear, { ok = true, status = "equipped", manifest = wear.operation.manifest, completed = 1 })
            end
        else
            pet.generation, c.world.scene_generation = 8, 3
            bag[4] = { inventory_type = 1, slot = 9, item_id = 1812002, quantity = 1 }
            if op.buy == 1 then bag[5] = { inventory_type = 1, slot = 2, item_id = 1812003, quantity = 1 } end
            resume(c, fill, { ok = true, status = "partial", withdrawn = 1, purchased = op.buy, spent = 1800 * op.buy })
            local wear = handoff(c, "pet_wear_set")
            assert(wear.operation.manifest == (op.buy == 1 and "1812002:9;1812003:2;" or "1812002:9;"))
            bag[4], bag[5], pet.equipment["24"] = nil, nil, 1812002
            if op.buy == 1 then pet.equipment["25"] = 1812003 end
            resume(c, wear, {
                ok = true,
                status = "equipped",
                manifest = wear.operation.manifest,
                completed = 1 + op.buy,
                set_complete = false,
            })
            local hp = handoff(c, "pet_hp")
            assert(hp.operation.item_id == 2000016 and hp.operation.slot == 3)
            pet.hp_item = 2000016
            resume(c, hp, { ok = true, status = "bound", column = "hp" })
            if op.buy == 1 then
                local mp = handoff(c, "pet_mp")
                assert(mp.operation.item_id == 2000018 and mp.operation.slot == 4)
                pet.mp_item = 2000018
                resume(c, mp, { ok = true, status = "bound", column = "mp" })
            end
            local events = c:read("events.jsonl")
            assert(events:find("equipment_partial"), events)
        end
    end
    c:advance(22000)
    assert((c:read(wake) or "") == "", mode)
end
