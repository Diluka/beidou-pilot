-- 按秒调度日常照料。新宠、补给完成只触发两栏复核，不提前喂食。
-- 库存与采购共用 supply 计划；只取实际在包的 hp_item/mp_item，不用计划购买的物品代替。
local catalog = require("lib.care.catalog")
local pet = require("lib.care.pet")
local M = {}
local SLOTS = {"hp", "mp"}

-- 开书和装药看同一只出战宠物、当前挂件和药栏，登录快照不能替代。
function M.configurable(root, game, target)
    local facts = game.character.pet_care
    if not target or facts.active_count ~= 1 or not pet.allowed(root, "pet_hp")
        or not facts.hp_item or facts.hp_item < 0 or not facts.mp_item or facts.mp_item < 0 then return end
    local worn = facts.equipment
    return worn and {hp = worn["24"] == 1812002, mp = worn["25"] == 1812003}
end

function M.new(interval)
    return {interval = interval or 10, next_at = 0, seq = 0, checks = {}}
end

function M.step(state, obs)
    if obs.restocked then state.recheck = true end
    local food = obs.supply and obs.supply.roles and obs.supply.roles.food
    local count = food and food.item_id == catalog.food_id and food.have
    local pending = state.pending
    if pending then
        -- 药栏请求由主控取走，跨会话核验；只有喂食在本会话等待原序号的回执。
        local result = obs.result
        if pending.kind ~= "feed" or not result or result.seq ~= pending.seq then return end
        state.pending = nil
        local consumed = result.ok == true and count == pending.before - 1
        state.checks.feed = consumed and "confirmed" or "unconfirmed"
        if obs.now >= state.next_at then state.next_at = obs.now + state.interval end
    end

    if obs.now >= state.next_at and not state.slot_index then
        state.next_at = obs.now + state.interval
        state.slot_index, state.feed_due = 1, true
    end
    if state.recheck then
        state.slot_index, state.recheck = 1, false
    end
    if state.slot_index then
        while state.slot_index <= #SLOTS do
            local slot = SLOTS[state.slot_index]
            state.slot_index = state.slot_index + 1
            local target = obs.supply and obs.supply[slot .. "_item"]
            local actual = obs.slots and obs.slots[slot]
            if obs.owned ~= true or not obs.configurable or obs.configurable[slot] ~= true then
                state.checks[slot] = "skipped"
            elseif not target then
                state.checks[slot] = "no_target"
            elseif type(actual) ~= "number" or actual < 0 or actual % 1 ~= 0 then
                -- 0 才表示确认空栏；不可读不改写。
                state.checks[slot] = "unknown"
            elseif actual == target then
                state.checks[slot] = "correct"
            else
                state.checks[slot] = "pending"
                state.pending = {kind = "set_potion", slot = slot, item_id = target}
                return state.pending
            end
        end
        state.slot_index = nil
    end

    if state.feed_due then
        state.feed_due = false
        -- 宠物食品作用于出战宠物中饱满度最低的一只。只观测消耗，不自行扣减库存或采购。
        local fullness = obs.fullness
        if obs.owned == true and obs.active == true and type(fullness) == "number" and fullness >= 0
            and fullness < 70 and type(count) == "number" and count > 0 then
            state.checks.feed = "pending"
            state.seq = state.seq + 1
            state.pending = {kind = "feed", item_id = catalog.food_id, quantity = 1, before = count, seq = state.seq}
            return state.pending
        end
        state.checks.feed = "skipped"
    end
end

return M
