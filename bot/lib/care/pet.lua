-- 每次登录一次准备。商城只发整套请求；出战和穿戴共用同一套实物核验。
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

-- 清单经过原生终态；只传一个字符串。价格 0 只用于首次询价，不能用来核算余额。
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

-- 依照预设的前置顺序交接整段待穿清单，不按背包位置排序，也不复用商城报价清单。
local function wear_manifest(items, positions, worn)
    local entries = {}
    for i = worn + 2, #items do
        local id = items[i].item_id
        local slot = positions[tostring(id)]
        if not slot or slot <= 0 then return end
        entries[#entries + 1] = ("%d:%d;"):format(id, slot)
    end
    return table.concat(entries)
end

-- 正数是装备栏原槽，负数是实时穿戴槽。只有回执确认的前缀能换槽，其余均须留在原位。
local function prepare(state, obs, items)
    if obs.owned ~= true or obs.pet_id ~= state.pet_id or obs.instance ~= state.instance or obs.slot ~= state.slot then
        return finish(state, "pet_changed")
    end
    if obs.count ~= #items - 1 then return finish(state, "equipment_changed") end
    local worn = 0
    for i = 2, #items do
        local pos = obs.positions[tostring(items[i].item_id)]
        if not pos then return finish(state, "equipment_changed") end
        if pos < 0 then
            if worn ~= i - 2 then return finish(state, "equip_unconfirmed") end
            worn = worn + 1
        end
        if state.positions then
            local original = state.positions[tostring(items[i].item_id)]
            if obs.completed ~= nil and i >= state.worn + 2 and pos < 0 then
                if obs.occupied[original] then return finish(state, "equip_unconfirmed") end
            elseif pos ~= original then
                return finish(state, "equipment_changed")
            end
        end
    end
    if obs.completed ~= nil then
        if worn - state.worn ~= obs.completed or (obs.result.status == "equipped") ~= (worn == #items - 1) then
            return finish(state, "equip_unconfirmed")
        end
        -- 反复受击而一件都没穿上时只允许重新避险一次；有实际进度才恢复额度。
        if obs.completed == 0 and state.no_progress then return finish(state, "wear_interrupted") end
        state.no_progress = obs.completed == 0 or nil
    end
    state.positions, state.worn = obs.positions, worn
    if not obs.active then
        if state.resume_only or obs.completed ~= nil then return finish(state, "summon_unconfirmed") end
        return {kind = "pet_summon", item_id = state.pet_id, slot = state.slot}
    end
    local next_item = items[worn + 2]
    if not next_item then return finish(state, "ready") end
    return {kind = "pet_wear_set", item_id = next_item.item_id, slot = obs.positions[tostring(next_item.item_id)],
        pet_id = state.pet_id, instance = tonumber(state.instance), manifest = wear_manifest(items, obs.positions, worn)}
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
    if op.kind ~= "pet_wear_set" or not state.positions or not state.worn then return false end
    local item = items[state.worn + 2]
    return item and op.item_id == item.item_id and op.slot == state.positions[tostring(item.item_id)]
        and op.pet_id == state.pet_id and op.instance == tonumber(state.instance)
        and op.manifest and op.manifest == wear_manifest(items, state.positions, state.worn)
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
            state.pet_id = obs.pet_id
            return {kind = "summon", pet_id = obs.pet_id}
        end
        return finish(state, obs.active == true and "active" or "summon_unconfirmed")
    end
    if not state.manifest and not state.resume_only then
        if not result then return end
        if not obs.owned or obs.pet_id ~= state.pet_id then return finish(state, "pet_unconfirmed") end
        return finish(state, result.ok == true and obs.active == true and "active" or "summon_unconfirmed")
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
