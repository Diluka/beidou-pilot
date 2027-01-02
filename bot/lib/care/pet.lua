-- 每次登录一次准备。无宠才首购；已有宠物先穿现物，再补缺件。
local catalog = require("lib.care.catalog")
local config = require("lib.config")
local M = {}

-- 商城整套操作可能直接成交，询价前就要具备消费权限。已有实物召唤和续穿不花点券。
function M.allowed(root, kind)
    if not config.enabled(root, "pet") then return false end
    if kind == "pet_set" or kind == "pet_set_login" or kind == "claim_newbie" then
        return config.enabled(root, "pet_buy") and config.enabled(root, "cash")
            and (kind ~= "claim_newbie" or config.enabled(root, "rewards"))
    end
    if kind == "pet_hp" or kind == "pet_mp" then return config.enabled(root, "potions") end
    return true
end

function M.new()
    return {done = false}
end

local function finish(state, reason)
    state.done, state.reason = true, reason
end

-- 清单经过原生终态；只传一个字符串。价格 0 只标识商品，不能用来核算余额。
local function manifest(items)
    local entries = {}
    for i, item in ipairs(items) do
        entries[i] = ("%d:%d:%d;"):format(item.item_id, item.sn, item.price or 0)
    end
    return table.concat(entries)
end

local function quoted(preset, text)
    if type(text) ~= "string" then return end
    local offers = {}
    for id, sn, price in text:gmatch("(%d+):(%d+):(%d+);") do
        offers[tonumber(id)] = {item_id = tonumber(id), sn = tonumber(sn), price = tonumber(price)}
    end
    local plan = catalog.plan(preset, offers)
    if plan and manifest(plan.items) == text then return plan end
end

local function preset_for(id)
    for _, preset in ipairs(catalog.presets) do
        if preset.pet_id == id then return preset end
    end
end

-- 前 24 槽内的前置可在同一批先穿。扩容槽算持有，不能双击，也不再取购。
local function wear_plan(items, positions)
    local plan = {worn = 0, positions = {}}
    local entries, missing = {}, {}
    local function available(key)
        return positions[key] and positions[key] <= 24
    end
    for i = 2, #items do
        local id = items[i].item_id
        local key = tostring(id)
        local slot = positions[key]
        if not slot then
            missing[#missing + 1] = id
        else
            plan.positions[key] = slot
            if slot < 0 then
                plan.worn = plan.worn + 1
            elseif slot <= 24 and (id < 1812004 or id > 1812007 or available("1812000") and available("1812001")
                and (id ~= 1812005 or available("1812004"))) then
                plan.first = plan.first or key
                entries[#entries + 1] = ("%d:%d;"):format(id, slot)
            end
        end
    end
    plan.manifest = table.concat(entries)
    if #missing > 0 then plan.missing = table.concat(missing, ",") end
    return plan
end

-- 只看同一出战宠物的实时装备，不用背包变化推断穿戴，也不因操作报错否认已达目标。
function M.settle_wear(state, care, op, result)
    local target = care and care.pets and care.pets[1]
    if not target or care.character_id ~= state.character_id or not care.equipment then
        return "pet_inventory_unknown"
    end
    if #care.pets ~= 1 or care.active_count ~= 1 or not target.active
        or target.instance ~= state.instance or target.item_id ~= state.pet_id then return "pet_target_changed" end
    local equipped = {}
    for _, id in pairs(care.equipment) do equipped[id] = true end
    local total, worn = 0, 0
    for key in op.manifest:gmatch("(%d+):%d+;") do
        total = total + 1
        if equipped[tonumber(key)] then worn = worn + 1 end
    end
    if worn == total then
        state.no_progress = nil
        local items = catalog.items(preset_for(state.pet_id))
        for i = 2, #items do
            if not equipped[items[i].item_id] then return nil, true end
        end
        state.missing = nil
        return "ready"
    end
    if result.ok then
        local completed = type(result.completed) == "number" and math.tointeger(result.completed)
        if result.status ~= "interrupted" or not completed or completed < 0 or worn < completed
            or result.character_id ~= state.character_id or result.manifest ~= op.manifest
            or result.pet_id ~= op.pet_id or result.instance ~= op.instance then return "equip_unconfirmed" end
    elseif result.reason ~= "pet_wear_unconfirmed" and care.generation == state.generation and result.cause ~= "window_changed"
        and result.cause ~= "inventory_focus_changed" then return result.reason or "equip_unconfirmed" end
    -- 工作流只重排仍未达的现物。切图交还输入不消耗节点重试次数。
    local stalled = worn == 0 and care.generation == state.generation
    if stalled and state.no_progress then return "wear_interrupted" end
    state.no_progress = stalled or nil
end

-- 正数是背包槽，负数是实时穿戴槽。后续步骤按当前实物重排。
local function prepare(state, obs, items)
    if obs.owned ~= true or obs.pet_id ~= state.pet_id or obs.instance ~= state.instance or obs.slot ~= state.slot then
        return finish(state, "pet_changed")
    end
    local plan = wear_plan(items, obs.positions)
    if plan.missing and not state.resume_only then
        return finish(state, "equipment_changed")
    end
    state.positions, state.worn, state.missing = plan.positions, plan.worn, plan.missing
    if not obs.active then
        if state.resume_only then return finish(state, "summon_unconfirmed") end
        return {kind = "pet_summon", item_id = state.pet_id, slot = state.slot}
    end
    local first = plan.first
    -- 缺前置的装备仍算持有。先用完当前能穿的实物，再一次进店处理剩余缺件。
    if not first and plan.missing and state.fill_buy ~= nil then
        state.manifest = manifest(items)
        return {kind = "pet_fill", pet_id = state.pet_id, instance = tonumber(state.instance),
            manifest = state.manifest, buy = state.fill_buy}
    end
    if not first then return finish(state, plan.worn == #items - 1 and "ready" or "equipment_partial") end
    return {kind = "pet_wear_set", item_id = tonumber(first), slot = obs.positions[first],
        pet_id = state.pet_id, instance = tonumber(state.instance), manifest = plan.manifest}
end

-- 核验上次发出的动作，不从进度重发。预设可以跨会话重建，实际价格必须与上次完全一致。
function M.matches(state, op)
    local preset = preset_for(state.pet_id)
    if not preset or op.kind ~= state.phase then return false end
    local items = catalog.items(preset)
    if not items then return false end
    if not state.resume_only then
        if state.quoted then
            if not quoted(preset, state.manifest) then return false end
        elseif state.manifest ~= manifest(items) then return false end
        if not state.instance then
            if op.kind == "claim_newbie" then return state.quoted end
            return (op.kind == "pet_set" or op.kind == "pet_set_login") and op.manifest == state.manifest
        end
        if op.kind == "pet_summon" then return op.item_id == state.pet_id and op.slot == state.slot end
    end
    if not state.positions or not state.worn or op.pet_id ~= state.pet_id or op.instance ~= tonumber(state.instance) then
        return false
    end
    local plan = wear_plan(items, state.positions)
    if plan.worn ~= state.worn or plan.missing ~= state.missing then return false end
    local first = plan.first
    if op.kind == "pet_fill" then
        return state.resume_only and not first and plan.missing and op.buy == state.fill_buy
            and (op.buy == 0 or op.buy == 1) and op.manifest == state.manifest and state.manifest == manifest(items)
    end
    return op.kind == "pet_wear_set" and first and (state.resume_only or not plan.missing)
        and op.item_id == tonumber(first) and op.slot == state.positions[first] and op.manifest == plan.manifest
end

function M.step(state, obs)
    if state.done then return end
    local result = obs.result
    if not state.pet_id then
        if obs.purchase and obs.owned == false and not obs.active then
            if #catalog.presets == 0 then return finish(state, "no_preset") end
            local preset = catalog.presets[math.random(#catalog.presets)]
            local items, reason = catalog.items(preset)
            if not items then return finish(state, reason) end
            state.pet_id, state.manifest = preset.pet_id, manifest(items)
            return {kind = obs.login and "pet_set_login" or "pet_set", manifest = state.manifest}
        end
        if obs.owned ~= true then return finish(state, "ownership_unknown") end
        if obs.active == false then
            if type(obs.pet_id) ~= "number" or obs.pet_id <= 0 or obs.pet_id % 1 ~= 0 then
                return finish(state, "pet_unconfirmed")
            end
            -- 已有宠物的召唤回执由主控在下一会话核验，不进入整套购买进度。
            return {kind = "summon", pet_id = obs.pet_id}
        end
        return finish(state, obs.active == true and "active" or "summon_unconfirmed")
    end
    local preset = preset_for(state.pet_id)
    if not preset then return finish(state, "no_preset") end
    if state.instance then
        local items, reason = catalog.items(preset)
        if not items then return finish(state, reason) end
        return prepare(state, obs, items)
    end
    if not result then return end
    if obs.claimed then
        if obs.owned then return finish(state, "ownership_changed") end
        return {kind = "pet_set", manifest = state.manifest}
    end
    if result.status == "stored_in_locker" then return finish(state, "stored_in_locker") end
    local plan = quoted(preset, result.manifest)
    if not plan or (state.quoted and result.manifest ~= state.manifest) then return finish(state, "offer_changed") end
    local credit = type(result.credit) == "number" and math.tointeger(result.credit)
    if not credit or credit < 0 then return finish(state, "credit_unknown") end
    if result.status == "insufficient_credit" then
        if obs.owned or result.items or result.credit_after or credit >= plan.total then
            return finish(state, "purchase_unconfirmed")
        end
        if state.quoted then return finish(state, "insufficient_credit") end
        state.quoted, state.manifest = true, result.manifest
        return {kind = "claim_newbie"}
    end
    if result.status ~= "delivered_set" or credit < plan.total or type(result.items) ~= "table"
        or #result.items ~= #plan.items or result.credit_after ~= credit - plan.total then
        return finish(state, "purchase_unconfirmed")
    end
    for i, item in ipairs(plan.items) do
        local row = result.items[i]
        credit = credit - item.price
        if type(row) ~= "table" or row.item_id ~= item.item_id or row.sn ~= item.sn or row.price ~= item.price
            or row.credit_after ~= credit or type(row.instance) ~= "string" or not row.instance:match("^[1-9]%d*$") then
            return finish(state, "purchase_unconfirmed")
        end
        if i == 1 then
            if row.slot ~= obs.slot or row.instance ~= obs.instance then return finish(state, "pet_changed") end
        elseif not row.slot or row.slot ~= obs.positions[tostring(item.item_id)] or row.slot <= 0 then
            return finish(state, "delivery_mismatch")
        end
    end
    state.quoted, state.manifest, state.instance, state.slot = true, result.manifest, obs.instance, obs.slot
    return prepare(state, obs, plan.items)
end

return M
