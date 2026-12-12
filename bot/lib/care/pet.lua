-- 每次启动一个状态；由调用方交接动作，并在收到终局回执时提供新的观测。
-- owned=false 必须能排除所有已有宠物；未出战、背包未命中均不足以判定。
local catalog = require("lib.care.catalog")
local M = {}

function M.new(random)
    return {random = random or math.random, seq = 0, done = false}
end

local function finish(state, reason)
    state.done, state.reason = true, reason
end

local function issue(state, action)
    state.seq = state.seq + 1
    action.seq = state.seq
    state.pending = action
    return action
end

-- 已有和新购宠物共用出战核验。pet_id 只在能唯一确定召唤目标时提供。
local function prepare(state, obs)
    local target = state.summon_target or (state.preset and state.preset.pet_id)
    if obs.owned ~= true or (target and obs.pet_id ~= target) then return finish(state, "pet_unconfirmed") end
    if obs.active == false and not state.summon_target then
        local id = obs.pet_id
        if type(id) ~= "number" or id <= 0 or id % 1 ~= 0 then return finish(state, "pet_unconfirmed") end
        state.summon_target = id
        return issue(state, {kind = "summon", pet_id = id})
    end
    if obs.active ~= true then return finish(state, "summon_unconfirmed") end
    if not state.preset then return finish(state, "active") end

    -- 除自带能力外，技能与配饰都以对应装备实际穿戴为准。每次推进都复核前面的槽位。
    local equipment = obs.equipment or {}
    for _, item in ipairs(state.plan.items) do
        if item.kind ~= "pet" then
            local id = item.item_id
            local equipped = equipment[id]
            if equipped == false and not state.attempted[id] then
                state.attempted[id] = true
                return issue(state, {kind = "equip", pet_id = target, item_id = id, skill = item.skill})
            end
            if equipped ~= true then return finish(state, "equip_unconfirmed") end
        end
    end
    return finish(state, "ready")
end

function M.step(state, obs)
    if state.done then return end
    local pending = state.pending
    if pending then
        local result = obs.result
        if not result or result.seq ~= pending.seq then return end
        state.pending = nil
        if pending.kind == "buy" then
            -- 商城扣费不能证明物品已到账。任一后验不成立都不继续花钱，也不重发。
            if result.ok ~= true or result.delivered ~= true or result.item_id ~= pending.item_id
                or result.sn ~= pending.sn or result.price ~= pending.price
                or obs.nx_credit ~= pending.credit_before - pending.price then
                return finish(state, "purchase_unconfirmed")
            end
            -- 商城只确认保管箱到账时，先绑定实际物品实例取出；未进背包不继续消费。
            if result.delivery == "locker" then
                if type(result.instance) ~= "string" or result.instance == "" then
                    return finish(state, "withdraw_unconfirmed")
                end
                return issue(state, {kind = "withdraw", item_id = pending.item_id, instance = result.instance,
                    price = pending.price, credit = obs.nx_credit})
            elseif result.delivery and result.delivery ~= "inventory" then
                return finish(state, "purchase_unconfirmed")
            end
            state.remaining = state.remaining - pending.price
            state.index = state.index + 1
        elseif pending.kind == "withdraw" then
            if result.ok ~= true or result.in_inventory ~= true or result.item_id ~= pending.item_id
                or result.instance ~= pending.instance or obs.nx_credit ~= pending.credit then
                return finish(state, "withdraw_unconfirmed")
            end
            state.remaining = state.remaining - pending.price
            state.index = state.index + 1
        elseif pending.kind ~= "claim_newbie" and result.ok ~= true then
            return finish(state, pending.kind .. "_unconfirmed")
        end
    end

    if not state.preset then
        -- 召唤后即使所有权变得不可读或出现矛盾，也只能核验原目标，不得转入首购。
        if state.summon_target or obs.owned == true then return prepare(state, obs) end
        if obs.owned ~= false or obs.active == true then return finish(state, "ownership_unknown") end
        if #catalog.presets == 0 then return finish(state, "no_preset") end
        state.preset = catalog.presets[state.random(#catalog.presets)]
        local plan, reason = catalog.plan(state.preset, obs.offers)
        if not plan then return finish(state, reason) end
        state.plan, state.index, state.remaining = plan, 1, plan.total
        state.attempted = {}
    end

    local item = state.plan.items[state.index]
    if not item then return prepare(state, obs) end
    if state.index == 1 and (obs.owned ~= false or obs.active == true) then
        return finish(state, "ownership_changed")
    end
    local credit = obs.nx_credit
    if type(credit) ~= "number" or credit < 0 or credit % 1 ~= 0 then return finish(state, "credit_unknown") end
    if credit < state.remaining then
        if state.claim_requested or state.index > 1 then return finish(state, "insufficient_credit") end
        state.claim_requested = true
        return issue(state, {kind = "claim_newbie"})
    end
    -- 福利只以重读的实际点券为准。按原清单复核所有未买商品，不换宠、不改价。
    for i = state.index, #state.plan.items do
        local expected = state.plan.items[i]
        local offer = obs.offers and obs.offers[expected.item_id]
        if not offer or offer.item_id ~= expected.item_id or offer.sn ~= expected.sn or offer.price ~= expected.price then
            return finish(state, "offer_changed")
        end
    end
    return issue(state, {
        kind = "buy",
        item_id = item.item_id,
        sn = item.sn,
        price = item.price,
        credit_before = credit,
    })
end

return M
