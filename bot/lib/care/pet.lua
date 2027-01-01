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

-- 已穿的前置也必须已穿；在包的前置可在同一批先穿。药包、配饰不依赖拾取装备。
local function wear_plan(items, positions)
    local plan = {worn = 0, count = 0, pending = {}}
    local entries, missing = {}, {}
    for i = 2, #items do
        local id = items[i].item_id
        local key = tostring(id)
        local slot = positions[key]
        if not slot then
            missing[#missing + 1] = id
        else
            plan.count = plan.count + 1
            local eligible = true
            if id >= 1812004 and id <= 1812007 then
                local magnet, pouch, boots = positions["1812000"], positions["1812001"], positions["1812004"]
                eligible = magnet and pouch and (id ~= 1812005 or boots)
                if slot < 0 and (not eligible or magnet > 0 or pouch > 0 or id == 1812005 and boots > 0) then
                    return
                end
            end
            if slot < 0 then
                plan.worn = plan.worn + 1
            elseif eligible then
                plan.pending[#plan.pending + 1] = key
                entries[#entries + 1] = ("%d:%d;"):format(id, slot)
            end
        end
    end
    plan.manifest = table.concat(entries)
    if #missing > 0 then plan.missing = table.concat(missing, ",") end
    return plan
end

-- 正数是装备栏原槽，负数是实时穿戴槽。只有回执确认的前缀能换槽，其余均须留在原位。
local function prepare(state, obs, items)
    if obs.owned ~= true or obs.pet_id ~= state.pet_id or obs.instance ~= state.instance or obs.slot ~= state.slot then
        return finish(state, "pet_changed")
    end
    local plan = wear_plan(items, obs.positions)
    if not plan or plan.count ~= obs.count or plan.missing and not state.resume_only then
        return finish(state, "equipment_changed")
    end
    if state.positions then
        local previous = wear_plan(items, state.positions)
        if not previous or previous.count ~= obs.count or (obs.completed or 0) > #previous.pending then
            return finish(state, "equipment_changed")
        end
        local moved = {}
        for i = 1, obs.completed or 0 do moved[previous.pending[i]] = true end
        for key, original in pairs(state.positions) do
            local pos = obs.positions[key]
            if moved[key] then
                if not pos or pos >= 0 or obs.occupied[original] then return finish(state, "equip_unconfirmed") end
            elseif pos ~= original then return finish(state, "equipment_changed") end
        end
    end
    if obs.completed ~= nil then
        if plan.worn - state.worn ~= obs.completed or (obs.result.status == "equipped") ~= (#plan.pending == 0)
            or obs.result.set_complete == true and plan.missing then
            return finish(state, "equip_unconfirmed")
        end
        -- 反复受击而一件都没穿上时只允许重新避险一次；有实际进度才恢复额度。
        if obs.completed == 0 and state.no_progress then return finish(state, "wear_interrupted") end
        state.no_progress = obs.completed == 0 or nil
    end
    state.positions, state.worn, state.missing = obs.positions, plan.worn, plan.missing
    if not obs.active then
        if state.resume_only or obs.completed ~= nil then return finish(state, "summon_unconfirmed") end
        return {kind = "pet_summon", item_id = state.pet_id, slot = state.slot}
    end
    local first = plan.pending[1]
    if not first then return finish(state, plan.missing and "equipment_partial" or "ready") end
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
    if op.kind ~= "pet_wear_set" or not state.positions or not state.worn then return false end
    local plan = wear_plan(items, state.positions)
    local first = plan and plan.pending[1]
    return first and plan.worn == state.worn and plan.missing == state.missing and (state.resume_only or not plan.missing)
        and op.item_id == tonumber(first) and op.slot == state.positions[first]
        and op.pet_id == state.pet_id and op.instance == tonumber(state.instance)
        and op.manifest == plan.manifest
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
