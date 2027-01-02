-- 首购和中断续穿跨会话交接。只在产生下一步时开放接续，失败或终态不重放。
local pet = require("lib.care.pet")
local M = {}

local function positive(value)
    return type(value) == "number" and value > 0 and math.tointeger(value)
end

-- 同时核对现金栏、角色宠物实例、背包和实时装备。终态会把数字键转成字符串。
local function snapshot(game)
    local inv, actor = game.inventory, game.character
    local care = actor and actor.pet_care
    if not inv or inv.status ~= "ok" or inv.checksums_valid ~= true or type(inv.items) ~= "table"
        or (inv.unavailable and #inv.unavailable > 0) or not care or not positive(actor.id)
        or care.character_id ~= actor.id or not positive(care.generation) or care.inventory_complete ~= true
        or type(care.pets) ~= "table" or type(care.equipment) ~= "table" then return nil, "pet_inventory_unknown" end
    local facts = {generation = care.generation, positions = {}}
    local cash, cash_slots, equip_slots = nil, {}, {}
    for _, item in ipairs(inv.items) do
        local id, slot = positive(item.item_id), positive(item.slot)
        if not id then return nil, "pet_inventory_unknown" end
        local family = id // 10000
        if item.inventory_type == 1 or item.inventory_type == 5 then
            local slots = item.inventory_type == 1 and equip_slots or cash_slots
            if not slot or slots[slot] then return nil, "pet_inventory_unknown" end
            slots[slot] = true
        end
        if family == 500 then
            if cash or item.inventory_type ~= 5 or slot > 24 then return nil, "pet_changed" end
            cash = item
        elseif family == 180 or family == 181 then
            local key = tostring(id)
            if item.inventory_type ~= 1 then return nil, "equipment_changed" end
            facts.positions[key] = math.min(slot, facts.positions[key] or slot)
        end
    end
    for key, value in pairs(care.equipment) do
        local slot, id = positive(tonumber(key)), positive(value)
        if not slot or slot > 100 or tostring(slot) ~= key or not id then
            return nil, "equipment_changed"
        end
        facts.positions[tostring(id)] = -slot
    end
    local target = care.pets[1]
    if not cash then
        if #care.pets ~= 0 or care.active_count ~= 0 or next(facts.positions) then return nil, "pet_items_present" end
        for _, item in ipairs(inv.equipped or {}) do
            if not positive(item.item_id) then return nil, "pet_inventory_unknown" end
            local family = item.item_id // 10000
            if family == 500 or family == 180 or family == 181 then return nil, "pet_items_present" end
        end
        facts.owned = false
    else
        if #care.pets ~= 1 or target.item_id ~= cash.item_id or target.slot ~= cash.slot
            or type(target.active) ~= "boolean" or care.active_count ~= (target.active and 1 or 0) then
            return nil, "pet_changed"
        end
        if type(target.instance) ~= "string" or not target.instance:match("^[1-9]%d*$")
            or tonumber(target.instance) > 0xffffffff then return nil, "pet_instance_unknown" end
        facts.owned, facts.active = true, target.active
        facts.pet_id, facts.slot = math.tointeger(target.item_id), math.tointeger(target.slot)
        facts.instance = target.instance
    end
    return facts
end

local function advance(job, state, obs)
    local action = pet.step(state, obs)
    if not action then return nil, state.reason end
    state.phase, state.generation = action.kind, obs.generation
    job.startup = state
    return action
end

function M.begin(job, game, login)
    if job.startup then return nil, "pet_step_mismatch" end
    local obs, reason = snapshot(game)
    if not obs then return nil, reason end
    if obs.owned then return nil, "pet_items_present" end
    obs.purchase, obs.login = true, login
    return advance(job, {character_id = game.character.id}, obs)
end

-- 日常只穿实物；登录准备额外允许一次查保管箱，fill_buy=0 时只能取，不能买。
function M.resume_wear(job, game, fill_buy)
    if job.startup then return end
    local obs = snapshot(game)
    if not obs or not obs.active then return end
    local state = {resume_only = true, character_id = game.character.id, pet_id = obs.pet_id,
        instance = obs.instance, slot = obs.slot, fill_buy = fill_buy}
    local op, reason = advance(job, state, obs)
    if reason == "equipment_partial" or reason == "ready" then return nil, reason, state.missing end
    return op
end

local function matches(state, game, op)
    return state and state.phase and type(op) == "table" and game.character
        and game.character.id == state.character_id and pet.matches(state, op)
end

-- 避险后交接前再次读取，不消费回执，不重新选宠或发动作。
function M.validate(job, game, op)
    local state = job.startup
    if not matches(state, game, op) then return nil, "pet_step_mismatch" end
    local obs, reason = snapshot(game)
    if not obs then return nil, reason end
    if op.kind ~= "pet_wear_set" and obs.generation ~= state.generation then return nil, "pet_target_changed" end
    if not state.instance then
        if obs.owned then return nil, "pet_items_present" end
        return true
    end
    if obs.pet_id ~= state.pet_id or obs.instance ~= state.instance or obs.slot ~= state.slot
        or obs.active ~= (op.kind == "pet_wear_set" or op.kind == "pet_fill") then return nil, "pet_changed" end
    for key, pos in pairs(state.positions) do
        if obs.positions[key] ~= pos then return nil, "equipment_changed", obs end
    end
    for key in (state.missing or ""):gmatch("%d+") do
        if obs.positions[key] then return nil, "equipment_changed", obs end
    end
    return true
end

-- 尚未派发，只有同一原宠的装备变化可重算；不能沿用旧槽，也不能重开已完成的商城步骤。
function M.release(job, game, operation)
    local valid, reason, updated = M.validate(job, game, operation)
    if valid then return operation end
    local state = job.startup
    if not updated or not state.resume_only and operation.kind ~= "pet_wear_set" then return nil, reason end
    if state.resume_only then state.manifest = nil end
    state.positions, state.phase = nil, nil
    return advance(job, state, updated)
end

function M.step(job, game, operation, result)
    local state = job.startup
    local valid = matches(state, game, operation)
    if state then state.phase = nil end
    if not valid or type(result) ~= "table" then return nil, "pet_step_mismatch" end
    local kind = operation.kind
    local shop = kind == "pet_set_login" or kind == "pet_set" or kind == "pet_fill"
    if kind == "pet_wear_set" then
        local changed = state.wear_scene and state.wear_scene ~= game.world.scene_generation
        local status, worn = pet.settle_wear(state, game.character.pet_care, operation, result, changed)
        if status then return nil, status end
        -- 本批验收只读实穿；只有编排后续动作才需要重新定位背包。
        local obs, reason = snapshot(game)
        if not obs then return nil, worn and "wear_observed" or result.reason or reason end
        return advance(job, state, obs)
    elseif kind == "claim_newbie" then
        if not ((result.ok == true and (result.status == "claimed" or result.status == "already_claimed"))
            or (result.ok == false and result.status == "rejected")) then
            return nil, result.reason or "claim_unconfirmed"
        end
    elseif result.ok ~= true then return nil, result.reason or "pet_operation_failed" end
    if (shop or result.character_id ~= nil) and result.character_id ~= state.character_id then
        return nil, "pet_target_changed"
    end
    local obs, reason = snapshot(game)
    if not obs then return nil, reason end
    -- 派发前实物已齐时操作可直接成功，不需要为了换代次而进出商城。
    local already_owned = kind == "pet_fill" and result.status == "filled" and result.withdrawn == 0
        and result.purchased == 0 and result.spent == 0 and obs.generation == state.generation
    if shop and not already_owned then
        if obs.generation <= state.generation then return nil, "pet_target_changed" end
    elseif obs.generation ~= state.generation then return nil, "pet_target_changed" end
    if kind == "pet_fill" then
        if (result.status ~= "filled" and result.status ~= "partial") or result.pet_id ~= operation.pet_id
            or result.instance ~= operation.instance then return nil, "pet_purchase_unconfirmed" end
        -- 回图后原宠身份不变，物品和槽位按现场重建。无论取回几件，本轮都不再进店。
        state.fill_buy, state.manifest, state.positions = nil, nil, nil
    elseif kind == "pet_summon" and (result.status ~= "active" or not obs.active) then
        return nil, "summon_unconfirmed"
    end
    obs.result, obs.claimed = result, kind == "claim_newbie"
    return advance(job, state, obs)
end

return M
